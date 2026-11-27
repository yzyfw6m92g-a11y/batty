import Foundation

/// Low Power Mode and Stay Awake both need root. After a one-time setup (one admin prompt)
/// they run through a narrow sudo rule with no password; until then each change prompts.
enum PrivilegedHelper {
    static let awakeHelper = "/usr/local/libexec/batterybar-awake"

    /// True when the no-password rule is installed.
    static func isInstalled() -> Bool {
        run("/usr/bin/sudo", ["-n", "-l", "/usr/bin/pmset", "-a", "lowpowermode", "1"]) == 0
    }

    /// Runs a command as root without a password if allowed; returns false if not set up.
    static func runWithoutPassword(_ arguments: [String]) -> Bool {
        run("/usr/bin/sudo", ["-n"] + arguments) == 0
    }

    /// Runs a command as root through the macOS admin prompt (password / Touch ID).
    static func runWithPrompt(_ arguments: [String]) -> Bool {
        let command = arguments.map(shellQuote).joined(separator: " ")
        let script = "do shell script \(appleScriptQuote(command)) with administrator privileges"
        return run("/usr/bin/osascript", ["-e", script]) == 0
    }

    /// No-password first. If the helper isn't set up yet, the ONE password prompt both runs the
    /// command and installs the helper, so this is the last time macOS asks.
    static func runAsRoot(_ arguments: [String]) -> Bool {
        if runWithoutPassword(arguments) { return true }
        guard let setup = Bundle.main.path(forResource: "helper-setup", ofType: "sh"),
              let awake = Bundle.main.path(forResource: "awake", ofType: "sh") else {
            return runWithPrompt(arguments)
        }
        // sh -c 'setup install user awake; exec "$@"' — the setup failing never blocks the action.
        let script = "/bin/sh \"$0\" install \"$1\" \"$2\" >/dev/null 2>&1; shift 3; exec \"$@\""
        return runWithPrompt(["/bin/sh", "-c", script, setup, NSUserName(), awake, "--"] + arguments)
    }

    static func install() -> Bool {
        guard let setup = Bundle.main.path(forResource: "helper-setup", ofType: "sh"),
              let awake = Bundle.main.path(forResource: "awake", ofType: "sh") else { return false }
        return runWithPrompt(["/bin/sh", setup, "install", NSUserName(), awake])
    }

    static func uninstall() -> Bool {
        guard let setup = Bundle.main.path(forResource: "helper-setup", ofType: "sh") else { return false }
        return runWithPrompt(["/bin/sh", setup, "uninstall"])
    }

    @discardableResult
    private static func run(_ tool: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func appleScriptQuote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
