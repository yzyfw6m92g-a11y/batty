import Foundation

/// Low Power Mode and Stay Awake both need root. After a one-time setup (one admin prompt)
/// they run through a narrow sudo rule with no password; until then each change prompts.
enum PrivilegedHelper {
    static let awakeHelper = "/usr/local/libexec/batterybar-awake"

    /// The root-owned copy of the fan helper (the app's own copy can't be trusted with a no-password
    /// rule: anyone could swap it).
    static let fanHelper = "/usr/local/libexec/batron-fan"
    /// Raised whenever the helper's commands change, so an older installed copy is replaced.
    static let fanHelperVersion = "7"

    private static var bundledFanHelper: String? {
        Bundle.main.url(forAuxiliaryExecutable: "batron-fan")?.path
    }

    /// The installed fan helper is there and speaks this app's version (asking needs no root).
    static func fanHelperCurrent() -> Bool {
        // Once it's current it stays current while this app runs (only this app replaces it), so
        // don't ask again on every change of speed.
        fanHelperLock.lock()
        defer { fanHelperLock.unlock() }
        if fanHelperKnownCurrent { return true }
        fanHelperKnownCurrent = askFanHelperVersion()
        return fanHelperKnownCurrent
    }

    private static let fanHelperLock = NSLock()
    nonisolated(unsafe) private static var fanHelperKnownCurrent = false

    private static func askFanHelperVersion() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: fanHelper)
        process.arguments = ["version"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        process.waitUntilExit()
        return text.trimmingCharacters(in: .whitespacesAndNewlines) == fanHelperVersion
    }

    /// Runs the fan helper as root. Without a password when it's set up; otherwise (if allowed) one
    /// admin prompt that installs it and runs the command, so it's the last time macOS asks.
    static func runFan(_ arguments: [String], allowPrompt: Bool) -> Bool {
        // An older helper is installed (version 4 and before hand the fans back at 100 degrees):
        // replace it with the one password prompt. Only when the user is clicking, once per run of
        // the app, and never again for a version this app has already installed, so a version
        // check that comes out wrong can't turn into a prompt on every click.
        if allowPrompt, shouldOfferUpdate() {
            if installAndRunFan(arguments) {
                UserDefaults.standard.set(fanHelperVersion, forKey: installedKey)
                markHelperCurrent()
                return true
            }
        }
        // Whatever helper is installed, if it can do this without a password, that's the end of it.
        if runWithoutPassword([fanHelper] + arguments) { return true }
        // It's set up but the command failed. With a current helper that means the fans refused
        // (another fan app holds them): a password wouldn't change that, so don't ask. Only an
        // older helper that may not know this command is worth replacing.
        if runWithoutPassword([fanHelper, "version"]) && fanHelperCurrent() { return false }
        guard allowPrompt, installAndRunFan(arguments) else { return false }
        UserDefaults.standard.set(fanHelperVersion, forKey: installedKey)
        markHelperCurrent()
        return true
    }

    private static let installedKey = "fan.helperInstalled"
    nonisolated(unsafe) private static var offeredUpdate = false

    /// True once per run of the app, when an installed helper answers with an older version and
    /// this app hasn't already installed its own.
    private static func shouldOfferUpdate() -> Bool {
        fanHelperLock.lock()
        let offered = offeredUpdate
        fanHelperLock.unlock()
        guard !offered, FileManager.default.isExecutableFile(atPath: fanHelper), !fanHelperCurrent(),
              UserDefaults.standard.string(forKey: installedKey) != fanHelperVersion else { return false }
        fanHelperLock.lock()
        offeredUpdate = true
        fanHelperLock.unlock()
        return true
    }

    private static func markHelperCurrent() {
        fanHelperLock.lock()
        fanHelperKnownCurrent = true
        fanHelperLock.unlock()
    }

    /// The one admin prompt: installs the helper and the no-password rule, then runs the command.
    private static func installAndRunFan(_ arguments: [String]) -> Bool {
        guard let setup = Bundle.main.path(forResource: "helper-setup", ofType: "sh"),
              let awake = Bundle.main.path(forResource: "awake", ofType: "sh"), let fan = bundledFanHelper else { return false }
        let script = "/bin/sh \"$0\" install \"$1\" \"$2\" \"$3\" >/dev/null 2>&1; shift 4; exec \"$@\""
        return runWithPrompt(["/bin/sh", "-c", script, setup, NSUserName(), awake, fan, "--", fanHelper] + arguments)
    }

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
        let fan = bundledFanHelper ?? ""
        let script = "/bin/sh \"$0\" install \"$1\" \"$2\" \"$3\" >/dev/null 2>&1; shift 4; exec \"$@\""
        return runWithPrompt(["/bin/sh", "-c", script, setup, NSUserName(), awake, fan, "--"] + arguments)
    }

    static func install() -> Bool {
        guard let setup = Bundle.main.path(forResource: "helper-setup", ofType: "sh"),
              let awake = Bundle.main.path(forResource: "awake", ofType: "sh") else { return false }
        return runWithPrompt(["/bin/sh", setup, "install", NSUserName(), awake, bundledFanHelper ?? ""])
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
