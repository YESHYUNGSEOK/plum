import XCTest
import GhosttyVt
@testable import PlumKit

/// What a terminal holds while nobody looks at it: scrollback that stopped
/// changing is compressed, in the app and in the host, and reads back the
/// same; a tab no view shows has no copy of its screen.
final class TerminalMemoryTests: XCTestCase {
    private func wait(_ what: String, until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        while !done(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertTrue(done(), what)
    }

    private func write(_ text: String, to session: TerminalSession) {
        session.withTerminal { terminal in
            Array(text.utf8).withUnsafeBufferPointer { _ = ghostty_terminal_vt_write(terminal, $0.baseAddress!, $0.count) }
        }
    }

    func testSettledHistoryIsCompressedAndReadsBackTheSame() {
        let session = TerminalSession(cols: 100, rows: 30)
        var log = ""
        for i in 0..<60_000 { log += "\u{1b}[32mok\u{1b}[0m step \(i): compiled src/file\(i % 300).swift in \(i % 97)ms\r\n" }
        write(log, to: session)
        let before = session.residentBytes
        XCTAssertGreaterThan(before, 4 << 20)

        session.compressScrollbackIfSettled() // first look
        // A program redrawing in place (an agent's spinner) leaves the history as it was.
        write("\u{1b}[3;5H⠋ working (12s)", to: session)
        session.compressScrollbackIfSettled()
        wait("compressed to under a third") { session.residentBytes < before / 3 }

        var top = GhosttyTerminalScrollViewport()
        top.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_TOP
        session.withTerminal { _ = ghostty_terminal_scroll_viewport($0, top) }
        let text = session.screenText()
        XCTAssertTrue(text.contains("compiled src/file"), "history reads back: \(text.prefix(200))")
        XCTAssertEqual(text.split(separator: "\n").first.map(String.init)?.hasPrefix("ok step "), true)
    }

    func testHistoryThatKeepsChangingWaits() {
        let session = TerminalSession(cols: 100, rows: 30)
        let lines = (0..<20_000).map { "line \($0) of output that scrolls\r\n" }.joined()
        write(lines, to: session)
        let before = session.residentBytes
        session.compressScrollbackIfSettled()
        write(lines, to: session) // scrolled since the first look
        session.compressScrollbackIfSettled()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertGreaterThanOrEqual(session.residentBytes, before, "not while it scrolls")
        session.compressScrollbackIfSettled()
        wait("compressed once it settles") { session.residentBytes < before / 2 }
    }

    func testTheHostCompressesTheTerminalsItKeeps() throws {
        let socket = NSTemporaryDirectory() + "plum-host-test-\(UUID().uuidString.prefix(8)).sock"
        let host = TerminalHost(socketPath: socket)
        try host.listen()
        defer { unlink(socket) }
        let client = try XCTUnwrap(TerminalHostClient(socketPath: socket, executable: "/nonexistent"))
        defer { for session in client.list() { client.close(session.id) } }
        let id = UUID()
        let opened = try XCTUnwrap(client.open(
            id: id, workspace: UUID(), shell: "/bin/zsh", cwd: NSTemporaryDirectory(),
            environment: ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "ZDOTDIR": "/nonexistent"],
            cols: 100, rows: 30, command: "sleep 0.5; for i in {1..60000}; do echo \"line $i of a long build log\"; done; echo END-MARK"))
        close(opened.fd) // the app goes away: the host parses from here on
        var last: UInt64 = 0
        wait("the output has all arrived") {
            let now = host.parkedResidentBytes(id)
            defer { last = now }
            Thread.sleep(forTimeInterval: 0.3)
            return now > 2 << 20 && now == last
        }
        host.compressScrollback()
        host.compressScrollback()
        XCTAssertLessThan(host.parkedResidentBytes(id), last / 2, "compressed from \(last)")
        let attached = try XCTUnwrap(client.attach(id: id))
        let session = TerminalSession(id: id, cols: attached.cols, rows: attached.rows)
        session.attach(fd: attached.fd, pid: attached.pid, remote: .init(resize: { _, _, _, _ in }, end: { client.close(id) }))
        wait("the screen comes back from compressed history") { session.screenText().contains("END-MARK") }
    }

    func testAHiddenTabLetsGoOfItsScreenCopyAndGetsItBackWhenShown() {
        let session = TerminalSession(cols: 40, rows: 5)
        write("first frame\r\n", to: session)
        func rows() -> [String] {
            session.withFrame { state in
                var count: UInt16 = 0
                ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_ROWS, &count)
                return [String](repeating: "", count: Int(count))
            }
        }
        XCTAssertEqual(rows().count, 5)
        session.releaseRenderState()
        session.releaseRenderState() // twice: nothing left to let go
        write("while hidden\r\n", to: session)
        XCTAssertEqual(rows().count, 5, "made again for the next frame")
        // Mid synchronized update, a new copy is filled anyway: it has no frame to keep.
        session.releaseRenderState()
        write("\u{1b}[?2026hhalf", to: session)
        session.withFrame { state in
            var dirty = GHOSTTY_RENDER_STATE_DIRTY_FALSE
            ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_DIRTY, &dirty)
            XCTAssertEqual(dirty, GHOSTTY_RENDER_STATE_DIRTY_FULL)
        }
        XCTAssertTrue(session.screenText().contains("while hidden"))
    }
}
