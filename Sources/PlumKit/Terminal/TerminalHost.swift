import CPty
import Foundation
import GhosttyVt
import Security

@_silgen_name("csops_audittoken")
private func csopsAuditToken(_ pid: pid_t, _ ops: UInt32, _ data: UnsafeMutableRawPointer,
                             _ size: Int, _ token: UnsafeMutablePointer<audit_token_t>) -> Int32
@_silgen_name("csops")
private func csops(_ pid: pid_t, _ ops: UInt32, _ data: UnsafeMutableRawPointer, _ size: Int) -> Int32

/// The process that keeps terminals alive while Plum isn't running.
///
/// Plum starts it once (the same executable, `--terminal-host <socket>`).
/// It owns every pty: shells, agents and dev servers keep running when the
/// app quits, and the app attaches to them again when it starts.
///
/// While the app is attached, the host only passes bytes along; the app's
/// own terminal parses them. When the app quits it hands each terminal's
/// screen over (`park`), and from then on the host parses the output into a
/// terminal of its own. Attaching again sends that screen back as VT
/// sequences, scrollback and modes included, and the host stops parsing.
/// Nothing is parsed twice while the app runs.
///
/// Protocol: a connection starts with one JSON line. `open` and `attach`
/// answer with one JSON line and then carry the terminal: output from the
/// host, input to it. Every other request is answered with one JSON line,
/// and more requests may follow on the same connection.
public final class TerminalHost {
    /// Bumped whenever the protocol or what the host does changes. Each
    /// build starts a host of its own for its new terminals; the hosts of
    /// earlier releases keep theirs, and the app attaches to them too.
    public static let version = 6
    /// The oldest host this app still attaches to. Raising it loses the
    /// terminals of every host older than it at the next update, so don't:
    /// change the protocol only by adding to it. The update check reads it
    /// from the new app's Info.plist (`PlumOldestHostVersion`, bundle.sh).
    public static let oldestCompatibleVersion = 6

    private let socketPath: String
    private let lock = NSLock()
    private var sessions: [String: HostSession] = [:]
    private var connectedClients = 0
    private var lastActivity = Date()
    /// Going down with the Mac: terminals ending now keep their saved output.
    private var terminating = false

    public init(socketPath: String) {
        self.socketPath = socketPath
    }

    /// The socket a store's host listens on. In the per-user temporary
    /// folder (a socket path must stay under 104 bytes), named after the
    /// store so a test instance never reaches the user's terminals.
    public static func socketPath(for store: Store) -> String {
        socketPath(for: store, version: version, codeHash: HostIdentity.ownHash)
    }

    /// The sockets of other builds' hosts of this store that this app can
    /// attach to: version `oldestCompatibleVersion` or later. Whether one
    /// may be trusted is checked when connecting.
    public static func earlierHostSockets(for store: Store) -> [String] {
        let folder = NSTemporaryDirectory(), own = socketPath(for: store)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return names.compactMap { name in
            let parts = name.split(separator: "-")
            guard name.hasPrefix("plum-host-"), name.hasSuffix(".sock"), parts.count == 5, parts[3] == Substring(storeHash(store)),
                  let version = Int(parts[2]), (oldestCompatibleVersion...self.version).contains(version),
                  folder + name != own else { return nil }
            return folder + name
        }.sorted()
    }

    public static func legacySocketPath(for store: Store) -> String {
        socketPath(for: store, version: 1)
    }

    private static func socketPath(for store: Store, version: Int, codeHash: String? = nil) -> String {
        let suffix = codeHash.map { "-\($0.prefix(12))" } ?? ""
        return NSTemporaryDirectory() + "plum-host-\(version)-\(storeHash(store))\(suffix).sock"
    }

    private static func storeHash(_ store: Store) -> String {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325 // FNV-1a: the same every launch, unlike hashValue
        for byte in store.directory.standardizedFileURL.path.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100_0000_01B3
        }
        return String(hash, radix: 16)
    }

    /// Whether a host of this store's, of any version, is listening other than
    /// those at `asked`: one this app couldn't ask may still hold terminals.
    /// Only connects; nothing is sent.
    public static func hasHosts(for store: Store, besides asked: [String]) -> Bool {
        let folder = NSTemporaryDirectory(), mark = "-\(storeHash(store))"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return names.contains { name in
            guard name.hasPrefix("plum-host-"), name.hasSuffix(".sock"),
                  name.contains(mark + ".") || name.contains(mark + "-"), !asked.contains(folder + name) else { return false }
            return isListening(folder + name)
        }
    }

    /// Whether something listens on the socket at `path`. Only connects; nothing is sent.
    static func isListening(_ path: String) -> Bool {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 }
        }
    }

    /// Starts the store's host at app launch if it isn't running, without
    /// waiting: it gets ready while AppKit and the window do, and the shells
    /// of the first tabs start sooner. The app's client then waits for this
    /// one instead of starting another.
    public static func prelaunch(store: Store, executable: String) {
        DispatchQueue.global(qos: .userInitiated).async {
            let path = socketPath(for: store) // reads this build's code, as the app would anyway
            if !isListening(path) { TerminalHostClient.launchOnce(executable: executable, socketPath: path) }
        }
    }

    /// Runs the host until it has had no terminals for a minute.
    public static func run(socketPath: String) -> Never {
        HostIdentity.prepare()
        guard HostIdentity.acceptsParent(getppid()) else { exit(1) }
        signal(SIGPIPE, SIG_IGN) // a vanished app is noticed by its writes failing
        signal(SIGHUP, SIG_IGN)
        let host = TerminalHost(socketPath: socketPath)
        do { try host.listen() } catch { exit(1) }
        // A restart or logout of the Mac asks before it kills: the latest output goes to disk first.
        signal(SIGTERM, SIG_IGN)
        let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        terminate.setEventHandler { host.terminate() }
        terminate.resume()
        while true {
            sleep(15)
            host.saveTerminals()
            host.compressScrollback()
            if host.idle(for: 60) { exit(0) }
        }
    }

    /// Saves the output of each terminal that has printed since it was
    /// last saved, and then stopped for a while (`HostSession.save`).
    /// Called every 15 seconds; `final` saves them all, as the host ends.
    func saveTerminals(final: Bool = false) {
        lock.lock()
        let all = Array(sessions.values)
        lock.unlock()
        all.forEach { $0.save(final: final) }
    }

    private func terminate() -> Never {
        lock.lock()
        terminating = true
        lock.unlock()
        saveTerminals(final: true)
        exit(0)
    }

    /// Bytes the terminal with `id` holds while the host parses it itself.
    func parkedResidentBytes(_ id: UUID) -> UInt64 { session(id.uuidString)?.parkedResidentBytes ?? 0 }

    /// Compresses the scrollback of the terminals it parses itself (no app
    /// attached) that stopped changing since the last call.
    func compressScrollback() {
        lock.lock()
        let all = Array(sessions.values)
        lock.unlock()
        all.forEach { $0.compressScrollback() }
    }

    func idle(for seconds: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return sessions.isEmpty && connectedClients == 0 && Date().timeIntervalSince(lastActivity) > seconds
    }

    /// Starts accepting connections on a thread of its own.
    public func listen() throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard socketPath.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            socketPath.withCString { _ = strcpy(raw.baseAddress!.assumingMemoryBound(to: CChar.self), $0) }
        }
        let lockFD = open(socketPath + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lockFD >= 0 else { throw POSIXError(.EIO) }
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { close(lockFD); throw POSIXError(.EADDRINUSE) }
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        guard server >= 0 else { close(lockFD); throw POSIXError(.EIO) }
        var listening = false
        defer {
            if !listening { close(server); close(lockFD) }
        }
        _ = fcntl(server, F_SETFD, FD_CLOEXEC)
        _ = fcntl(lockFD, F_SETFD, FD_CLOEXEC)
        var existing = stat()
        if lstat(socketPath, &existing) == 0 {
            guard existing.st_mode & S_IFMT == S_IFSOCK else { throw POSIXError(.EEXIST) }
            let probe = socket(AF_UNIX, SOCK_STREAM, 0)
            guard probe >= 0 else { throw POSIXError(.EIO) }
            guard fcntl(probe, F_SETFL, O_NONBLOCK) >= 0 else { close(probe); throw POSIXError(.EIO) }
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            let error = errno
            close(probe)
            guard connected != 0, error == ECONNREFUSED else { throw POSIXError(.EADDRINUSE) }
            guard unlink(socketPath) == 0 else { throw POSIXError(.EIO) }
        } else if errno != ENOENT {
            throw POSIXError(.EIO)
        }
        let previous = umask(0o077) // the terminals are the user's alone
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        umask(previous)
        guard bound == 0, Darwin.listen(server, 16) == 0 else { throw POSIXError(.EADDRINUSE) }
        let acceptor = Thread { [weak self] in
            defer { close(server); close(lockFD) }
            while true {
                let connection = accept(server, nil, nil)
                if connection < 0 { if errno == EINTR { continue }; return }
                _ = fcntl(connection, F_SETFD, FD_CLOEXEC)
                var on: Int32 = 1
                setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                var timeout = timeval(tv_sec: 2, tv_usec: 0)
                guard setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
                    close(connection)
                    continue
                }
                Connection.widen(connection)
                guard let self else { close(connection); return }
                let handler = Thread { self.serve(Connection(fd: connection)) }
                handler.name = "plum.host.connection"
                handler.start()
            }
        }
        acceptor.name = "plum.host.accept"
        acceptor.start()
        listening = true
    }

    // MARK: Requests

    private func serve(_ connection: Connection) {
        var authenticated = false
        defer {
            if authenticated {
                lock.lock()
                connectedClients -= 1
                lock.unlock()
            }
        }
        while let line = connection.readLine() {
            // An agent's hook: `<tab id> <state> [message]`, kept for the app.
            guard let request = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                if let status = StatusMessage.parse(String(decoding: line, as: UTF8.self)) {
                    session(status.tab.uuidString)?.report(status.status, message: status.message)
                }
                return connection.close()
            }
            // Only Plum's GUI may control shells; agent hooks send plain status lines.
            if !authenticated {
                guard HostIdentity.acceptsClient(connection.fd) else { return connection.close() }
                authenticated = true
                lock.lock()
                connectedClients += 1
                lock.unlock()
            }
            var noTimeout = timeval(tv_sec: 0, tv_usec: 0)
            guard setsockopt(connection.fd, SOL_SOCKET, SO_RCVTIMEO, &noTimeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
                return connection.close()
            }
            lock.lock()
            lastActivity = Date()
            lock.unlock()
            let op = request["op"] as? String ?? ""
            let id = request["id"] as? String ?? ""
            switch op {
            case "open", "attach":
                // From here on the connection carries the terminal.
                return carry(connection, request: request, id: id, open: op == "open")
            case "resize":
                session(id)?.resize(cols: request.uint16("cols"), rows: request.uint16("rows"),
                                    width: request.uint16("width"), height: request.uint16("height"))
                connection.writeJSON(["ok": true])
            case "park":
                let length = request["length"] as? Int ?? 0
                guard let snapshot = connection.read(count: length) else { return connection.close() }
                session(id)?.park(snapshot: snapshot, received: request["received"] as? Int ?? 0)
                // The app's view of the agent's state, read or not: newer than the last hook's.
                session(id)?.report((request["status"] as? String).flatMap(AgentStatus.init(rawValue:)) ?? .idle,
                                    message: request["message"] as? String ?? "")
                connection.writeJSON(["ok": true])
            case "close":
                session(id)?.hangUp()
                connection.writeJSON(["ok": true])
            case "list":
                lock.lock()
                let list = sessions.values.sorted { $0.started < $1.started }.map {
                    ["id": $0.id, "workspace": $0.workspace, "cols": Int($0.size.cols), "rows": Int($0.size.rows)] as [String: Any]
                }
                lock.unlock()
                connection.writeJSON(["ok": true, "sessions": list])
            case "hello":
                connection.writeJSON(["ok": true, "version": Self.version])
            default:
                connection.writeJSON(["ok": false])
            }
        }
        connection.close()
    }

    /// The one pinned host from before version 6 (see AppModel.start): the
    /// exact process, and the exact code it was started with.
    fileprivate static func isLegacyHost(_ fd: Int32, _ legacy: (hash: String, pid: pid_t, version: UInt32)) -> Bool {
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
              size == MemoryLayout<audit_token_t>.size,
              pid_t(bitPattern: token.val.5) == legacy.pid,
              token.val.7 == legacy.version else { return false }
        var hash = [UInt8](repeating: 0, count: 20)
        let result = hash.withUnsafeMutableBytes {
            csopsAuditToken(pid_t(bitPattern: token.val.5), 5, $0.baseAddress!, $0.count, &token)
        }
        return result == 0 && hash.map { String(format: "%02x", $0) }.joined() == legacy.hash
    }

    private func session(_ id: String) -> HostSession? {
        lock.lock()
        defer { lock.unlock() }
        return sessions[id]
    }

    private func carry(_ connection: Connection, request: [String: Any], id: String, open: Bool) {
        var session = self.session(id)
        if session == nil, open {
            let environment = request["env"] as? [String: String] ?? [:]
            session = try? HostSession(
                id: id, workspace: request["workspace"] as? String ?? "",
                shell: request["shell"] as? String ?? "/bin/zsh", cwd: request["cwd"] as? String ?? NSHomeDirectory(),
                environment: environment, cols: request.uint16("cols"), rows: request.uint16("rows"),
                command: request["command"] as? String, input: request["input"] as? String,
                save: (request["save"] as? String).flatMap { $0.hasPrefix("/") ? $0 : nil }
            ) { [weak self] ended in
                guard let self else { return }
                lock.lock()
                if sessions[ended.id] === ended { sessions[ended.id] = nil }
                lastActivity = Date()
                let keep = terminating
                lock.unlock()
                // Its program ended: nothing to show again. Unless the Mac is going down.
                if !keep { ended.forgetSaved() }
            }
            if let session {
                lock.lock()
                sessions[id] = session
                lock.unlock()
            }
        }
        guard let session else {
            connection.writeJSON(["ok": false])
            return connection.close()
        }
        session.attach(connection)
    }
}

/// One terminal the host keeps: its pty, the program on it, and whoever is
/// attached to it.
private final class HostSession {
    let id: String
    let workspace: String
    let started = Date()
    private let master: Int32
    private let pid: pid_t
    /// Guards everything below. Output is written to the app while holding
    /// it, so bytes reach the app in the order the program wrote them.
    private let lock = NSLock()
    private var cols: UInt16
    private var rows: UInt16
    private var client: Connection?
    /// Bytes sent on the current connection since it attached, the screen
    /// it was sent first included.
    private var streamed = 0
    /// The latest output, for what was in flight when the app parked the
    /// terminal, or for a screen to start from if the app went away without
    /// parking (it crashed).
    private var tail = Tail(capacity: 512 * 1024)
    /// The terminal the host parses into while no app is attached.
    private var parked: GhosttyTerminal?
    /// The program has ended; nothing can attach any more.
    private var finished = false
    private var compression = ScrollbackCompression.Watch()
    /// What its agent last reported through a hook, for an app that wasn't
    /// running to hear it.
    private var status: (state: AgentStatus, message: String) = (.idle, "")
    /// Where its latest output is saved for the app: after a restart of
    /// the Mac the app shows it again. Bytes of output so far, and as they
    /// were when last saved and at the last `save`.
    private let savePath: String?
    private var printed = 0
    private var printedWhenSaved = 0
    private var printedAtLastLook = 0
    private var looksSinceSaved = 0

    var size: (cols: UInt16, rows: UInt16) {
        lock.lock()
        defer { lock.unlock() }
        return (cols, rows)
    }

    init(id: String, workspace: String, shell: String, cwd: String, environment: [String: String],
         cols: UInt16, rows: UInt16, command: String?, input: String? = nil, save: String? = nil,
         ended: @escaping (HostSession) -> Void) throws {
        self.id = id
        self.workspace = workspace
        savePath = save
        self.cols = max(cols, 1)
        self.rows = max(rows, 1)
        let shellName = "-" + (shell as NSString).lastPathComponent // leading "-" = login shell
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup(shellName), nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var child: pid_t = 0
        let fd = plum_pty_spawn(shell, argv, envp, cwd, self.cols, self.rows, &child)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        master = fd
        pid = child
        // A tab opened again after a restart (AppModel.reopen) shows what it
        // had before; that stays in what is saved of it, for the next one.
        if let save, let file = FileManager.default.contents(atPath: save), file.count < 4 << 20,
           let before = TerminalSession.reopenedScreen(file) {
            before.withUnsafeBytes { tail.append($0) }
        }

        let reader = Thread { [self] in
            // Batches go to the app in one write each: one wakeup of the app
            // per batch, not per kilobyte the pty hands over.
            TerminalIO.readOutput(from: master, batching: true) { bytes in
                output(bytes)
                return true
            }
            // The program ended: so does the app's tab.
            lock.lock()
            finished = true
            client?.shutdown()
            client = nil
            if let parked { ghostty_terminal_free(parked) }
            parked = nil
            compression = ScrollbackCompression.Watch() // another terminal, or none
            lock.unlock()
            close(master)
            var status: Int32 = 0
            waitpid(pid, &status, 0)
            ended(self)
        }
        reader.name = "plum.host.read"
        reader.qualityOfService = .userInteractive
        reader.start()

        // A command runs; input is only typed, for the user to run or not.
        let typed = (command.flatMap { $0.isEmpty ? nil : $0 + "\n" } ?? "") + (input ?? "")
        if !typed.isEmpty { type(typed) }
    }

    private func output(_ bytes: UnsafeRawBufferPointer) {
        lock.lock()
        defer { lock.unlock() }
        tail.append(bytes)
        printed += bytes.count
        streamed += bytes.count
        if let parked { ghostty_terminal_vt_write(parked, bytes.baseAddress!.assumingMemoryBound(to: UInt8.self), bytes.count) }
        if let client, !client.write(bytes) { detachLocked(client) }
    }

    /// Types `text` once the shell's line editor is reading, as the app
    /// does for a tab it starts itself.
    private func type(_ text: String) {
        let deadline = Date().addingTimeInterval(4)
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            while Date() < deadline {
                var attributes = termios()
                if tcgetattr(master, &attributes) == 0, attributes.c_lflag & tcflag_t(ICANON) == 0 { break }
                usleep(30_000)
            }
            writeInput(Data(text.utf8))
        }
    }

    private func writeInput(_ data: Data) {
        _ = data.withUnsafeBytes { TerminalIO.write(master, $0) }
    }

    /// Hands the terminal to `connection`: the answer line, then the parked
    /// screen if there is one, then output as it comes. Input read from the
    /// connection goes to the program until it closes.
    func attach(_ connection: Connection) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            connection.writeJSON(["ok": false])
            return connection.close()
        }
        if let previous = client { previous.shutdown() } // another app instance had it: this one takes over
        let screen = parked.map(Self.screen) ?? Data()
        if let parked { ghostty_terminal_free(parked) }
        parked = nil
        compression = ScrollbackCompression.Watch() // another terminal, or none
        client = connection
        streamed = screen.count
        connection.writeJSON(["ok": true, "pid": Int(pid), "cols": Int(cols), "rows": Int(rows),
                              "status": status.state.rawValue, "message": status.message])
        _ = screen.withUnsafeBytes { connection.write($0) }
        lock.unlock()

        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 16 * 1024, alignment: 16)
        defer { buffer.deallocate() }
        while true {
            let n = read(connection.fd, buffer.baseAddress, buffer.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { break }
            writeInput(Data(buffer[..<n]))
        }
        lock.lock()
        if client === connection { detachLocked(connection) }
        lock.unlock()
        connection.close()
    }

    /// The app went away without parking (it crashed, or was killed): start
    /// from the latest output kept, which is the best there is.
    private func detachLocked(_ connection: Connection) {
        guard client === connection else { return }
        client = nil
        connection.shutdown()
        if parked == nil {
            parked = makeTerminal()
            compression = ScrollbackCompression.Watch() // another terminal, or none
            tail.withBytes { feed(parked, $0) }
        }
    }

    /// The app is quitting and hands over its screen: `received` is how many
    /// bytes of this connection it had parsed into it. What it hadn't read
    /// yet is still in `tail`.
    func park(snapshot: Data, received: Int) {
        lock.lock()
        defer { lock.unlock() }
        if let parked { ghostty_terminal_free(parked) }
        let terminal = makeTerminal()
        snapshot.withUnsafeBytes { feed(terminal, $0) }
        let missing = max(0, streamed - received)
        tail.withBytes { feed(terminal, UnsafeRawBufferPointer(rebasing: $0.suffix(missing))) }
        parked = terminal
        compression = ScrollbackCompression.Watch() // another terminal, or none
    }

    func resize(cols: UInt16, rows: UInt16, width: UInt16, height: UInt16) {
        guard cols > 0, rows > 0 else { return }
        lock.lock()
        self.cols = cols
        self.rows = rows
        if let parked { ghostty_terminal_resize(parked, cols, rows, UInt32(width / max(cols, 1)), UInt32(height / max(rows, 1))) }
        lock.unlock()
        _ = plum_pty_resize(master, cols, rows, width, height)
    }

    func report(_ state: AgentStatus, message: String) {
        lock.lock()
        status = (state, message)
        lock.unlock()
    }

    /// Writes the latest output (`tail`, as it came from the program) where
    /// the app asked: `plum-screen 1 <cols> <rows>`, a newline, then the
    /// bytes. Only if there is output since the last time, and only once it
    /// has stopped since the last look, or 20 looks (5 minutes) on while it
    /// doesn't: an agent at work redraws all the time, and each save writes
    /// the whole tail. Written under the lock, so a terminal that has just
    /// ended isn't saved again after it was forgotten.
    // ponytail: a hard power-off loses up to 5 minutes of a busy terminal's
    // output, and 15-30 seconds of a quiet one's.
    func save(final: Bool = false) {
        guard let savePath else { return }
        lock.lock()
        defer { lock.unlock() }
        guard printed != printedWhenSaved, !finished else { return }
        let quiet = printed == printedAtLastLook
        printedAtLastLook = printed
        looksSinceSaved += 1
        guard final || quiet || looksSinceSaved >= 20 else { return }
        printedWhenSaved = printed
        looksSinceSaved = 0
        var data = Data("plum-screen 1 \(cols) \(rows)\n".utf8)
        tail.withBytes { data.append(contentsOf: $0) }
        try? data.write(to: URL(fileURLWithPath: savePath), options: .atomic)
    }

    func forgetSaved() {
        lock.lock()
        defer { lock.unlock() }
        if let savePath { unlink(savePath) }
    }

    /// See `TerminalHost.compressScrollback`. The lock is let go between
    /// steps, so output waits a few milliseconds at most.
    func compressScrollback() {
        lock.lock()
        guard let terminal = parked, ScrollbackCompression.isDue(terminal, &compression) else { return lock.unlock() }
        lock.unlock()
        while true {
            lock.lock()
            // Attached again meanwhile: the app's terminal is the one that counts now.
            guard let terminal = parked else { compression = ScrollbackCompression.Watch(); return lock.unlock() }
            let more = ScrollbackCompression.step(terminal, &compression)
            lock.unlock()
            if !more { return }
        }
    }

    /// Bytes the parked terminal holds; 0 while an app is attached.
    var parkedResidentBytes: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return parked.map(ScrollbackCompression.residentBytes) ?? 0
    }

    /// Closing a tab ends its shell, and with it the programs it started.
    func hangUp() {
        kill(pid, SIGHUP)
    }

    private func makeTerminal() -> GhosttyTerminal? {
        var terminal: GhosttyTerminal?
        guard ghostty_terminal_new(nil, &terminal, cols, rows) == GHOSTTY_SUCCESS, let terminal else { return nil }
        // As the app sets up its own (TerminalSession.configure).
        var scrollback = 10_000_000
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &scrollback)
        var kittyImageBytes: UInt64 = 0
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &kittyImageBytes)
        var graphemes = GhosttyTerminalModeConfig(mode: ghostty_mode_new(2027, false), value: true)
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, &graphemes)
        return terminal
    }

    private func feed(_ terminal: GhosttyTerminal?, _ bytes: UnsafeRawBufferPointer) {
        guard let terminal, let base = bytes.baseAddress, bytes.count > 0 else { return }
        ghostty_terminal_vt_write(terminal, base.assumingMemoryBound(to: UInt8.self), bytes.count)
    }

    /// The screen and its scrollback as VT sequences, with the modes,
    /// cursor and keyboard state that differ from a new terminal's. Not the
    /// palette: the app's colors are the app's.
    static func screen(_ terminal: GhosttyTerminal) -> Data {
        TerminalSession.formatVT(terminal)
    }
}

/// The most recent bytes, up to a capacity.
private struct Tail {
    private var bytes: [UInt8] = []
    private var start = 0
    let capacity: Int

    init(capacity: Int) { self.capacity = capacity }

    mutating func append(_ new: UnsafeRawBufferPointer) {
        if new.count >= capacity {
            bytes = Array(new.suffix(capacity))
            start = 0
            return
        }
        bytes.append(contentsOf: new)
        start += max(0, bytes.count - start - capacity)
        // Drop what fell off the front now and then, not on every append.
        if start > capacity { bytes.removeFirst(start); start = 0 }
    }

    func withBytes(_ body: (UnsafeRawBufferPointer) -> Void) {
        bytes[start...].withUnsafeBytes(body)
    }
}

/// A socket connection, read and written whole.
final class Connection {
    let fd: Int32
    private var closed = false

    init(fd: Int32) { self.fd = fd }

    /// A local socket's buffers start at 8 KB: output faster than that
    /// would stop the host at every few kilobytes, waiting for the app.
    static func widen(_ fd: Int32) {
        var size: Int32 = 256 * 1024
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Reads one line of JSON; nil once the other end has closed.
    func readJSON() -> [String: Any]? {
        readLine().flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    /// Reads one line, without its newline; nil once the other end has closed.
    func readLine() -> Data? {
        var line = Data()
        var byte: UInt8 = 0
        while true {
            let n = Darwin.read(fd, &byte, 1)
            if n < 0, errno == EINTR { continue }
            guard n == 1 else { return nil }
            if byte == 10 { break }
            line.append(byte)
            if line.count > 1 << 20 { return nil }
        }
        return line
    }

    func read(count: Int) -> Data? {
        guard (0...64 * 1024 * 1024).contains(count) else { return nil }
        var data = Data(count: count)
        var offset = 0
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            while offset < count {
                let n = Darwin.read(fd, raw.baseAddress! + offset, count - offset)
                if n > 0 { offset += n } else if n < 0, errno == EINTR { continue } else { return false }
            }
            return true
        }
        return ok ? data : nil
    }

    @discardableResult
    func writeJSON(_ object: [String: Any]) -> Bool {
        guard var line = try? JSONSerialization.data(withJSONObject: object) else { return false }
        line.append(10)
        return line.withUnsafeBytes { write($0) }
    }

    @discardableResult
    func write(_ bytes: UnsafeRawBufferPointer) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let n = Darwin.write(fd, bytes.baseAddress! + offset, bytes.count - offset)
            if n > 0 { offset += n } else if n < 0, errno == EINTR { continue } else { return false }
        }
        return true
    }

    /// Wakes whoever reads it; the reading thread closes it.
    func shutdown() { Darwin.shutdown(fd, SHUT_RDWR) }

    func close() {
        guard !closed else { return }
        closed = true
        Darwin.close(fd)
    }
}

private extension [String: Any] {
    func uint16(_ key: String) -> UInt16 {
        UInt16(clamping: self[key] as? Int ?? 0)
    }
}

// MARK: - Who may talk to whom

/// Which processes may drive a terminal host, and which hosts the app may
/// hand its terminals to.
///
/// - A host takes a client running its own code, or a newer release signed
///   as it is: Plum's identifier and Plum's release certificate. A build
///   signed ad-hoc (`bundle.sh`, a contributor's) has no certificate, so
///   its host takes only that exact build.
/// - The app trusts a host running its own code, or one of the releases
///   before it, listed by cdhash in its bundle (`released-code-hashes.txt`,
///   appended to by `release.sh`).
///
/// Both are read from what the kernel holds for the running process, not
/// from its files: an update replaces those, and a host started by the
/// release before keeps running the code it was started with. Only the
/// newer side's files are read, and they are the ones still on disk.
enum HostIdentity {
    /// This process's code, read once and early: an update may replace the
    /// files on disk while it runs.
    static let ownHash: String? = {
        var code: SecCode?, staticCode: SecStaticCode?, information: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, [], &information) == errSecSuccess,
              let identity = (information as? [String: Any])?[kSecCodeInfoUnique as String] as? Data else { return nil }
        return hex(identity)
    }()

    /// What another build must satisfy to drive this one's host: this code's
    /// designated requirement. For a release, Plum's identifier and release
    /// certificate; for a build signed ad-hoc, its own cdhash.
    static let ownRequirement: SecRequirement? = {
        var code: SecCode?, staticCode: SecStaticCode?, requirement: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }()

    /// The releases before this one: their hosts may hold terminals this app takes over.
    static let releasedHashes: Set<String> = releasedHashes(in: Bundle.main.bundleURL)

    /// Reads all of the above now, before anything can replace the files they come from.
    static func prepare() {
        _ = ownHash
        _ = ownRequirement
        _ = releasedHashes
    }

    static func releasedHashes(in app: URL) -> Set<String> {
        let file = app.appendingPathComponent("Contents/Resources/released-code-hashes.txt")
        return parse((try? String(contentsOf: file, encoding: .utf8)) ?? "")
    }

    /// One release per line: its cdhash (40 hex digits), then anything (its version). `#` starts a comment.
    static func parse(_ text: String) -> Set<String> {
        Set(text.split(whereSeparator: \.isNewline).compactMap { line in
            let hash = line.split(separator: " ").first.map { $0.lowercased() } ?? ""
            return hash.count == 40 && hash.allSatisfy(\.isHexDigit) ? hash : nil
        })
    }

    /// A host on the other end of `fd` the app may use, and its cdhash.
    static func trustedHost(_ fd: Int32) -> String? {
        guard let peer = peer(fd), peer.hash == ownHash || releasedHashes.contains(peer.hash) else { return nil }
        return peer.hash
    }

    /// Whether the client on the other end of `fd` may drive this host.
    static func acceptsClient(_ fd: Int32) -> Bool {
        guard var peer = peer(fd) else { return false }
        if peer.hash == ownHash { return true }
        let audit = withUnsafeBytes(of: &peer.token) { Data($0) }
        return satisfiesOwnRequirement([kSecGuestAttributeAudit as String: audit])
    }

    /// Whether the app that started this host may: the host runs only for Plum.
    static func acceptsParent(_ pid: pid_t) -> Bool {
        var status: UInt32 = 0, hash = [UInt8](repeating: 0, count: 20)
        guard csops(pid, 0, &status, MemoryLayout<UInt32>.size) == 0, status & 0x1 != 0, // CS_OPS_STATUS: CS_VALID
              hash.withUnsafeMutableBytes({ csops(pid, 5, $0.baseAddress!, $0.count) }) == 0 else { return false }
        return hex(Data(hash)) == ownHash || satisfiesOwnRequirement([kSecGuestAttributePid as String: NSNumber(value: pid)])
    }

    /// Whether the hosts in use will take `app` (a newer release, unpacked
    /// but not installed yet) and be trusted by it: it is signed as this
    /// app is, lists every host's code among its earlier releases, and still
    /// speaks every host's version.
    static func keepsTerminals(updatingTo app: URL, hosts: [(hash: String, version: Int)]) -> Bool {
        guard !hosts.isEmpty else { return true }
        var code: SecStaticCode?
        guard let ownRequirement, SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, [], ownRequirement) == errSecSuccess else { return false }
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        return keeps(hosts, trusted: releasedHashes(in: app), oldestVersion: info?["PlumOldestHostVersion"] as? Int)
    }

    static func keeps(_ hosts: [(hash: String, version: Int)], trusted: Set<String>, oldestVersion: Int?) -> Bool {
        hosts.allSatisfy { host in trusted.contains(host.hash) && oldestVersion.map { host.version >= $0 } == true }
    }

    private static func satisfiesOwnRequirement(_ attributes: [String: Any]) -> Bool {
        var code: SecCode?
        guard let ownRequirement, SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &code) == errSecSuccess,
              let code else { return false }
        return SecCodeCheckValidity(code, [], ownRequirement) == errSecSuccess
    }

    /// The process on the other end of `fd`, as the kernel holds it: its
    /// audit token, and its cdhash if its code is still valid.
    private static func peer(_ fd: Int32) -> (token: audit_token_t, hash: String)? {
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0, size == MemoryLayout<audit_token_t>.size else { return nil }
        let pid = pid_t(bitPattern: token.val.5)
        var status: UInt32 = 0, hash = [UInt8](repeating: 0, count: 20)
        guard csopsAuditToken(pid, 0, &status, MemoryLayout<UInt32>.size, &token) == 0, status & 0x1 != 0,
              hash.withUnsafeMutableBytes({ csopsAuditToken(pid, 5, $0.baseAddress!, $0.count, &token) }) == 0 else { return nil }
        return (token, hex(Data(hash)))
    }

    private static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
}

// MARK: - The app's side

/// The app's way to the terminal host: starts it when it isn't running,
/// and asks it for terminals.
public final class TerminalHostClient: @unchecked Sendable {
    public struct Session {
        public let id: UUID
        public let workspace: UUID
        public let cols: UInt16
        public let rows: UInt16
    }

    public let socketPath: String
    private let acceptedVersions: ClosedRange<Int>
    private let trustedLegacy: (hash: String, pid: pid_t, version: UInt32)?
    /// What the host said it is, and its code, once connected.
    public private(set) var version = 0
    public private(set) var codeHash: String?
    /// One connection for requests; terminals get connections of their own.
    private var control: Connection?
    private var rejectedHost = false
    private let lock = NSLock()

    /// Connects to the host for `socketPath`, starting it from `executable`
    /// if none is listening. Nil if it can't be reached.
    public init?(socketPath: String, executable: String) {
        self.socketPath = socketPath
        acceptedVersions = TerminalHost.version...TerminalHost.version
        trustedLegacy = nil
        if hello() { return }
        if rejectedHost { return nil }
        Self.launchOnce(executable: executable, socketPath: socketPath)
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if hello() { return }
            usleep(2_000) // a host is ready some 25 ms after it starts
        }
        return nil
    }

    /// Only reconnects to the known legacy host; never launches one.
    public init?(legacySocketPath: String, codeHash: String, pid: pid_t, pidVersion: UInt32) {
        socketPath = legacySocketPath
        acceptedVersions = 1...1
        trustedLegacy = (codeHash, pid, pidVersion)
        guard hello() else { return nil }
    }

    /// Connects to the host of an earlier release (`earlierHostSockets`)
    /// for the terminals it keeps; never launches one.
    public init?(earlierSocketPath: String) {
        socketPath = earlierSocketPath
        acceptedVersions = TerminalHost.oldestCompatibleVersion...TerminalHost.version
        trustedLegacy = nil
        guard hello() else { return nil }
    }

    deinit { control?.close() }

    private func hello() -> Bool {
        guard let reply = request(["op": "hello"]), let version = reply["version"] as? Int,
              acceptedVersions.contains(version) else { return false }
        self.version = version
        return true
    }

    private static let launchLock = NSLock()
    nonisolated(unsafe) private static var launched: [String: Date] = [:]

    /// Starts the host for `socketPath`, unless this app started one in the
    /// last two seconds (`TerminalHost.prelaunch`, at launch) that is still
    /// getting ready: a host is ready some 25 ms after it starts.
    static func launchOnce(executable: String, socketPath: String) {
        launchLock.lock()
        let starting = launched[socketPath].map { Date().timeIntervalSince($0) < 2 } ?? false
        if !starting { launched[socketPath] = Date() }
        launchLock.unlock()
        if !starting { launch(executable: executable, socketPath: socketPath) }
    }

    /// Starts the host in a session of its own, so it outlives the app and
    /// no terminal's hangup reaches it.
    private static func launch(executable: String, socketPath: String) {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        for fd: Int32 in 0...2 { posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0) }
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup(executable), strdup("--terminal-host"), strdup(socketPath), nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        posix_spawn(&pid, executable, &actions, &attributes, argv, environ)
        posix_spawn_file_actions_destroy(&actions)
        posix_spawnattr_destroy(&attributes)
    }

    private func connect() -> Connection? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        Connection.widen(fd)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            socketPath.withCString { _ = strncpy(raw.baseAddress!.assumingMemoryBound(to: CChar.self), $0, raw.count - 1) }
        }
        let originalFlags = fcntl(fd, F_GETFL)
        guard originalFlags >= 0, fcntl(fd, F_SETFL, originalFlags | O_NONBLOCK) >= 0 else {
            Darwin.close(fd)
            return nil
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if connected != 0 {
            guard errno == EINPROGRESS else { Darwin.close(fd); return nil }
            var ready = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            var error: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            guard poll(&ready, 1, 200) > 0,
                  getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0,
                  error == 0 else { Darwin.close(fd); return nil }
        }
        guard fcntl(fd, F_SETFL, originalFlags) >= 0 else { Darwin.close(fd); return nil }
        let trusted: Bool
        if let trustedLegacy {
            trusted = TerminalHost.isLegacyHost(fd, trustedLegacy)
            if trusted { codeHash = trustedLegacy.hash }
        } else if let hash = HostIdentity.trustedHost(fd) {
            (trusted, codeHash) = (true, hash)
        } else {
            trusted = false
        }
        guard trusted else {
            rejectedHost = true
            Darwin.close(fd)
            return nil
        }
        return Connection(fd: fd)
    }

    /// One request on the shared connection, and its answer.
    private func request(_ object: [String: Any], payload: Data? = nil) -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        for _ in 0..<2 { // once more on a fresh connection if the old one broke
            if control == nil { control = connect() }
            guard let control else { return nil }
            if control.writeJSON(object),
               payload.map({ data in data.withUnsafeBytes { control.write($0) } }) ?? true,
               let reply = control.readJSON() {
                return reply
            }
            control.close()
            self.control = nil
        }
        return nil
    }

    /// Starts a shell, or attaches if a terminal with this id is still
    /// running. The descriptor carries the terminal from then on.
    /// `command` is run once the shell reads input; `input` is typed after
    /// it and not run. The host keeps the latest output at `save` (a full
    /// path), for after a restart of the Mac.
    public func open(id: UUID, workspace: UUID, shell: String, cwd: String, environment: [String: String],
                     cols: UInt16, rows: UInt16, command: String?, input: String? = nil, save: String? = nil) -> Carried? {
        var request: [String: Any] = ["op": "open", "id": id.uuidString, "workspace": workspace.uuidString, "shell": shell, "cwd": cwd,
                                      "env": environment, "cols": Int(cols), "rows": Int(rows), "command": command ?? ""]
        request["input"] = input
        request["save"] = save
        return carry(request)
    }

    /// Attaches to a terminal still running; its screen comes first.
    public func attach(id: UUID) -> Carried? {
        carry(["op": "attach", "id": id.uuidString])
    }

    /// A terminal's connection, the shell's pid and the terminal's size.
    public struct Carried {
        public let fd: Int32
        public let pid: pid_t
        public let cols: UInt16
        public let rows: UInt16
        /// What the terminal's agent last reported, while the app was away too.
        public let status: AgentStatus
        public let message: String
    }

    private func carry(_ object: [String: Any]) -> Carried? {
        guard let connection = connect() else { return nil }
        guard connection.writeJSON(object), let reply = connection.readJSON(), reply["ok"] as? Bool == true else {
            connection.close()
            return nil
        }
        return Carried(fd: connection.fd, pid: pid_t(reply["pid"] as? Int ?? 0),
                       cols: UInt16(clamping: reply["cols"] as? Int ?? 80), rows: UInt16(clamping: reply["rows"] as? Int ?? 24),
                       status: (reply["status"] as? String).flatMap(AgentStatus.init(rawValue:)) ?? .idle,
                       message: reply["message"] as? String ?? "")
    }

    /// The terminals the host keeps, oldest first.
    public func list() -> [Session] {
        guard let reply = request(["op": "list"]), let list = reply["sessions"] as? [[String: Any]] else { return [] }
        return list.compactMap { item in
            guard let id = (item["id"] as? String).flatMap(UUID.init(uuidString:)),
                  let workspace = (item["workspace"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
            return Session(id: id, workspace: workspace,
                           cols: UInt16(clamping: item["cols"] as? Int ?? 80), rows: UInt16(clamping: item["rows"] as? Int ?? 24))
        }
    }

    public func resize(_ id: UUID, cols: UInt16, rows: UInt16, width: UInt16, height: UInt16) {
        _ = request(["op": "resize", "id": id.uuidString, "cols": Int(cols), "rows": Int(rows), "width": Int(width), "height": Int(height)])
    }

    /// Hands a terminal's screen, and its agent's state as the app saw it,
    /// to the host as the app quits.
    public func park(_ id: UUID, snapshot: Data, received: Int, status: AgentStatus = .idle) {
        _ = request(["op": "park", "id": id.uuidString, "received": received, "length": snapshot.count,
                     "status": status.rawValue], payload: snapshot)
    }

    /// Ends the terminal's shell.
    public func close(_ id: UUID) {
        _ = request(["op": "close", "id": id.uuidString])
    }
}
