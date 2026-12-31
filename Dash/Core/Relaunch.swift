import AppKit

/// Quits this Dash and opens it again once it has ended, so updated plugins load.
///
/// The new Dash must not be started first: it waits for the old one to end before it opens the
/// databases, while macOS reports it as opened (what the old one would quit on) only after that
/// wait. Each waited for the other, for the ten seconds that wait lasts at most.
enum Relaunch {
    /// Waits for process $1 to end (30 seconds at most: opening a Dash that's still running only
    /// brings it forward), then opens $2 with $3.
    private static let script = """
        tries=0
        while kill -0 "$1" 2>/dev/null && [ "$tries" -lt 300 ]; do sleep 0.1; tries=$((tries + 1)); done
        "$3" "$2"
        """

    /// Throws, with Dash still running, when the helper that reopens it can't start.
    @MainActor
    static func now() throws {
        try reopen(Bundle.main.bundleURL, after: ProcessInfo.processInfo.processIdentifier)
        NSApp.terminate(nil)
    }

    /// Starts the helper, which outlives Dash.
    @discardableResult
    static func reopen(_ app: URL, after process: pid_t, with opener: String = "/usr/bin/open") throws -> Process {
        let helper = Process()
        helper.executableURL = URL(filePath: "/bin/sh")
        helper.arguments = ["-c", script, "sh", String(process), app.path(percentEncoded: false), opener]
        try helper.run()
        return helper
    }
}
