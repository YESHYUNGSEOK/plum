import XCTest
@testable import PlumKit

/// A restart of the Mac ends every terminal with its host. The host saves
/// each one's latest output as it goes, and the app opens the tabs again
/// under it, with the command that takes an agent's conversation up again.
@MainActor
final class RestoreAfterRestartTests: XCTestCase {
    private let environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "ZDOTDIR": "/nonexistent"]

    private func wait(_ what: String, until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(8)
        while !done(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertTrue(done(), what)
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("plum-restart-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    func testTheHostSavesNewOutputOnlyAndForgetsItWhenTheTerminalEnds() throws {
        let folder = try temporaryFolder()
        let socket = NSTemporaryDirectory() + "plum-host-test-\(UUID().uuidString.prefix(8)).sock"
        let host = TerminalHost(socketPath: socket)
        try host.listen()
        defer { unlink(socket) }
        let client = try XCTUnwrap(TerminalHostClient(socketPath: socket, executable: "/nonexistent"))
        let id = UUID(), file = folder.appendingPathComponent(id.uuidString)
        let opened = try XCTUnwrap(client.open(id: id, workspace: UUID(), shell: "/bin/zsh", cwd: folder.path, environment: environment,
                                      cols: 60, rows: 12, command: "echo saved-$((40+2))", save: file.path))
        wait("the output is saved") {
            host.saveTerminals()
            return (try? Data(contentsOf: file)).flatMap(TerminalSession.savedScreen).map { String(decoding: $0, as: UTF8.self) }?.contains("saved-42") == true
        }
        XCTAssertTrue(String(decoding: try Data(contentsOf: file).prefix(20), as: UTF8.self).hasPrefix("plum-screen 1 60 12\n"))

        Thread.sleep(forTimeInterval: 0.3)
        host.saveTerminals()
        try FileManager.default.removeItem(at: file)
        host.saveTerminals()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "nothing new, nothing written")

        _ = write(opened.fd, "echo more\n", 10)
        wait("new output is saved again") { host.saveTerminals(); return FileManager.default.fileExists(atPath: file.path) }
        client.close(id)
        wait("a terminal that ended by itself isn't shown again") { client.list().isEmpty && !FileManager.default.fileExists(atPath: file.path) }
        close(opened.fd)
    }

    func testABusyTerminalIsSavedOnceItStopsOrEveryTwentyLooks() throws {
        let folder = try temporaryFolder()
        let socket = NSTemporaryDirectory() + "plum-host-test-\(UUID().uuidString.prefix(8)).sock"
        let host = TerminalHost(socketPath: socket)
        try host.listen()
        defer { unlink(socket) }
        let client = try XCTUnwrap(TerminalHostClient(socketPath: socket, executable: "/nonexistent"))
        defer { for session in client.list() { client.close(session.id) } }
        let id = UUID(), file = folder.appendingPathComponent(id.uuidString)
        let opened = try XCTUnwrap(client.open(id: id, workspace: UUID(), shell: "/bin/zsh", cwd: folder.path, environment: environment,
                                               cols: 60, rows: 12, command: "while true; do echo busy; sleep 0.01; done", save: file.path))
        defer { close(opened.fd) }
        DispatchQueue.global().async { var buffer = [UInt8](repeating: 0, count: 65536); while read(opened.fd, &buffer, buffer.count) > 0 {} }
        Thread.sleep(forTimeInterval: 0.5)
        for look in 1...19 {
            host.saveTerminals()
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "not while it prints (look \(look))")
            Thread.sleep(forTimeInterval: 0.1)
        }
        host.saveTerminals()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "the twentieth look saves it anyway")
        try FileManager.default.removeItem(at: file)
        Thread.sleep(forTimeInterval: 0.1) // more output since
        host.saveTerminals(final: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "the host ending saves it at once")
    }

    func testASavedScreenKeepsTheTextButNotTheProgramsModes() throws {
        // A program in the alternate screen, with mouse reporting on, then text.
        let raw = Data("plum-screen 1 40 10\n".utf8) + Data("\u{1b}[?1049h\u{1b}[?1000hhello \u{1b}[1mworld\u{1b}[0m".utf8)
        let screen = try XCTUnwrap(TerminalSession.savedScreen(raw))
        let session = TerminalSession(cols: 40, rows: 10)
        session.show(screen)
        XCTAssertTrue(session.screenText().contains("hello world"))
        let text = String(decoding: screen, as: UTF8.self)
        XCTAssertFalse(text.contains("?1049h") || text.contains("?1000h"), "modes stay behind: \(text.debugDescription)")
        XCTAssertNil(TerminalSession.savedScreen(Data("something else\nbytes".utf8)))
    }

    func testATabWhoseTerminalEndedWithTheMacOpensAgainWithItsOutputAndConversation() throws {
        let folder = try temporaryFolder()
        let store = Store(directory: folder.appendingPathComponent("state"))
        let project = Project(name: "checkout", path: folder.path)
        let kept = UUID(), endedBefore = UUID(), conversation = UUID().uuidString.lowercased()
        var state = AppState()
        state.projects = [project]
        state.tabs = [
            SavedTab(id: endedBefore, workspace: project.id, title: "gone"),
            SavedTab(id: kept, workspace: project.id, title: "kept", active: true,
                     agent: AgentSession(program: .claude, id: conversation, folder: folder.path)),
        ]
        try store.save(state)
        let screens = store.directory.appendingPathComponent("screens")
        try FileManager.default.createDirectory(at: screens, withIntermediateDirectories: true)
        try (Data("plum-screen 1 80 24\n".utf8) + Data("before-restart\r\n".utf8)).write(to: screens.appendingPathComponent(kept.uuidString))
        let stray = screens.appendingPathComponent(UUID().uuidString)
        try Data("plum-screen 1 80 24\nstray".utf8).write(to: stray)

        // The host after the restart: new, with nothing in it.
        let socket = TerminalHost.socketPath(for: store)
        let host = TerminalHost(socketPath: socket)
        try host.listen()
        defer { unlink(socket) }
        let client = try XCTUnwrap(TerminalHostClient(socketPath: socket, executable: "/nonexistent"))
        defer { for session in client.list() { client.close(session.id) } }

        let model = AppModel(store: store)
        model.restoreTabs(host: client, earlier: [])
        let tab = try XCTUnwrap(model.tabs[project.id]?.first)
        XCTAssertEqual(model.tabs[project.id]?.map(\.id), [kept], "the one that ended by itself stays closed")
        XCTAssertEqual(tab.customTitle, "kept")
        XCTAssertEqual(client.list().map(\.id), [kept], "a new shell, under the same id")
        XCTAssertEqual(tab.agentSession?.id, conversation)
        wait("the output from before, and the command typed under it") {
            let text = tab.session.screenText()
            return text.contains("before-restart") && text.contains("--resume \(conversation)")
        }
        XCTAssertFalse(tab.session.screenText().contains("No conversation found"), "typed, not run")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stray.path), "output no tab is kept for is removed")
        XCTAssertEqual(model.state.tabs.first?.agent?.id, conversation, "still offered after another restart")
        // Restarted again before the tab was used: what it had before is still there.
        host.saveTerminals(final: true)
        let again = try XCTUnwrap(TerminalSession.savedScreen(try Data(contentsOf: screens.appendingPathComponent(kept.uuidString))))
        XCTAssertTrue(String(decoding: again, as: UTF8.self).contains("before-restart"), "kept for the next restart")
        model.closeTab(kept)
    }

    func testResumingTakesTheFlagsTabsStartWith() throws {
        func model(_ change: (inout AppSettings) -> Void) throws -> AppModel {
            let store = Store(directory: try temporaryFolder())
            var state = AppState()
            change(&state.settings)
            try store.save(state)
            return AppModel(store: store)
        }
        let id = UUID().uuidString.lowercased()
        let plum = try model { $0.agentPermission = .fullAccess }
        XCTAssertEqual(plum.resumeCommand(AgentSession(program: .claude, id: id, folder: "/")),
                       #"claude --settings "$PLUM_CLAUDE_SETTINGS" --dangerously-skip-permissions --resume "# + id)
        XCTAssertEqual(plum.resumeCommand(AgentSession(program: .codex, id: id, folder: "/")),
                       "codex resume \(id) --dangerously-bypass-approvals-and-sandbox")
        XCTAssertNil(plum.resumeCommand(AgentSession(program: .claude, id: "$(rm -rf ~)", folder: "/")), "only an id is typed")
        let wrapped = try model { $0.codexCommand = "my-codex-wrapper" }
        XCTAssertEqual(wrapped.resumeCommand(AgentSession(program: .codex, id: id, folder: "/")), "codex resume \(id)")
    }

    func testTheConversationIsFoundInEachAgentsOwnFiles() throws {
        let home = try temporaryFolder()
        let id = UUID().uuidString.lowercased()
        let sessions = home.appendingPathComponent(".claude/sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try Data(#"{"pid":4242,"sessionId":"\#(id)","cwd":"/work"}"#.utf8).write(to: sessions.appendingPathComponent("4242.json"))
        XCTAssertEqual(ClaudeSessions.session(of: 4242, environment: [:], home: home.path),
                       AgentSession(program: .claude, id: id, folder: "/work"))
        XCTAssertNil(ClaudeSessions.session(of: 4243, environment: [:], home: home.path))

        let now = Date()
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: now)
        let day = home.appendingPathComponent(String(format: "sessions/%04d/%02d/%02d", parts.year!, parts.month!, parts.day!))
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        // Two Codex sessions in one folder, begun at 10:00 and 10:05.
        let later = UUID().uuidString.lowercased()
        for (session, began) in [(id, "2026-11-30T01:00:00.000Z"), (later, "2026-11-30T01:05:00.000Z")] {
            try Data(#"{"timestamp":"\#(began)","type":"session_meta","payload":{"cwd":"/work"}}"#.utf8 + [10])
                .write(to: day.appendingPathComponent("rollout-2026-11-30T10-00-00-\(session).jsonl"))
        }
        let format = ISO8601DateFormatter()
        func codex(started: String?, arguments: [String] = ["codex"], taken: Set<String> = [], in folder: String = "/work") -> String? {
            CodexSessions.session(in: folder, started: started.flatMap(format.date), arguments: arguments, taken: taken, home: home.path, now: now)?.id
        }
        XCTAssertEqual(codex(started: "2026-11-30T01:03:00Z"), later, "the first begun after the process started")
        XCTAssertEqual(codex(started: "2026-11-30T00:59:00Z"), id)
        XCTAssertEqual(codex(started: "2026-11-30T00:59:00Z", taken: [id]), later, "not the one another tab has")
        XCTAssertEqual(codex(started: nil, arguments: ["codex", "resume", "ABCDEF01-2345-4678-9ABC-DEF012345678", "--yolo"]),
                       "abcdef01-2345-4678-9abc-def012345678", "the one it was told to resume")
        XCTAssertNotNil(codex(started: "2026-11-30T02:00:00Z"), "none begun since: the folder's latest")
        XCTAssertNil(codex(started: nil, in: "/elsewhere"))
        XCTAssertEqual(CodexSessions.arguments(of: getpid()).first.map { ($0 as NSString).lastPathComponent }, (CommandLine.arguments[0] as NSString).lastPathComponent)
    }
}
