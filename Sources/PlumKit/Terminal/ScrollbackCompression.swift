import Foundation
import GhosttyVt

/// Compresses a terminal's scrollback once it stops changing, as Ghostty 1.4
/// does: history out of sight takes 70–90% less memory, and a page comes back
/// as soon as it is scrolled to, searched or copied.
///
/// A program redrawing its screen in place (an agent's spinner, a TUI) doesn't
/// count as a change: only history scrolling in, or being read back, does. So
/// the history of a terminal whose agent is busy redrawing is compressed too.
///
/// Every function here needs the terminal's lock, held by the caller.
enum ScrollbackCompression {
    /// What a terminal's history was at the last look.
    struct Watch {
        var activity: UInt64?
        /// Compressed since it last changed.
        var compressed = false
        /// A pass is under way.
        var running = false
    }

    /// The queue the app's passes run on, a step at a time.
    static let queue = DispatchQueue(label: "plum.scrollback-compression", qos: .utility)

    /// Whether the history is unchanged since the last look and not yet
    /// compressed: a pass is then due, and marked as running.
    static func isDue(_ terminal: GhosttyTerminal, _ watch: inout Watch) -> Bool {
        guard settled(terminal, &watch), !watch.compressed, !watch.running else { return false }
        watch.running = true
        return true
    }

    /// One step of a pass: at most `budget` of work. True if more remains;
    /// false once the pass ended, done or because the history changed.
    static func step(_ terminal: GhosttyTerminal, _ watch: inout Watch, budget: UInt64 = 3_000_000) -> Bool {
        guard settled(terminal, &watch) else { return false }
        let deadline = DispatchTime.now().uptimeNanoseconds + budget
        var result = GHOSTTY_TERMINAL_COMPRESSION_RESULT_PENDING
        repeat {
            guard ghostty_terminal_compress(terminal, GHOSTTY_TERMINAL_COMPRESSION_MODE_INCREMENTAL, &result) == GHOSTTY_SUCCESS else { break }
        } while result == GHOSTTY_TERMINAL_COMPRESSION_RESULT_PENDING && DispatchTime.now().uptimeNanoseconds < deadline
        guard result == GHOSTTY_TERMINAL_COMPRESSION_RESULT_PENDING else {
            watch.compressed = true
            watch.running = false
            return false
        }
        return true
    }

    /// Records the history's state; false if it changed since the last look.
    private static func settled(_ terminal: GhosttyTerminal, _ watch: inout Watch) -> Bool {
        var activity: UInt64 = 0
        guard ghostty_terminal_compression_activity(terminal, &activity) == GHOSTTY_SUCCESS else { return false }
        guard activity == watch.activity else {
            watch = Watch(activity: activity)
            return false
        }
        return true
    }

    /// Bytes of memory the terminal's screens hold, compressed pages counted at their compressed size.
    static func residentBytes(_ terminal: GhosttyTerminal) -> UInt64 {
        var usage = GhosttyTerminalMemoryUsage()
        usage.size = MemoryLayout<GhosttyTerminalMemoryUsage>.size
        guard ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MEMORY_USAGE, &usage) == GHOSTTY_SUCCESS else { return 0 }
        return usage.primary_resident_bytes + usage.alternate_resident_bytes
    }
}
