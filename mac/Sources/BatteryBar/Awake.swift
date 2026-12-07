import Foundation

/// "Stay Awake": keeps the Mac running — including with the lid closed — for a set time.
/// Uses `pmset disablesleep` (lid-closed sleep can't be blocked any other way), which needs
/// an administrator, so starting/stopping shows the macOS password / Touch ID prompt.
/// The root timer in awake.sh restores sleep on its own when time is up.
@MainActor
final class AwakeController: ObservableObject {
    enum Mode: String, CaseIterable, Identifiable {
        case minutes15, hour1, hours4, battery

        var id: String { rawValue }

        var title: String {
            switch self {
            case .minutes15: return "15m"
            case .hour1: return "1h"
            case .hours4: return "4h"
            case .battery: return "To 3%"
            }
        }

        /// Said in full, for tooltips.
        var spoken: String {
            switch self {
            case .minutes15: return "15 minutes"
            case .hour1: return "1 hour"
            case .hours4: return "4 hours"
            case .battery: return "until the battery reaches 3%"
            }
        }

        var seconds: Int? {
            switch self {
            case .minutes15: return 15 * 60
            case .hour1: return 60 * 60
            case .hours4: return 4 * 60 * 60
            case .battery: return nil
            }
        }
    }

    @Published private(set) var isOn = false
    @Published private(set) var mode: Mode?
    @Published private(set) var endsAt: Date?
    @Published private(set) var isBusy = false
    @Published private(set) var error: String?

    private var previewing = false
    private var timer: Timer?
    /// Bumped whenever the state is changed here, so a slower read started earlier is ignored.
    private var generation = 0
    private let modeKey = "awake.mode", endKey = "awake.endsAt"

    init() {
        mode = UserDefaults.standard.string(forKey: modeKey).flatMap(Mode.init(rawValue:))
        let end = UserDefaults.standard.double(forKey: endKey)
        endsAt = end > 0 ? Date(timeIntervalSince1970: end) : nil
        refreshState()
        // Only while it's on: that's when the root timer can end it behind our back.
        let timer = Timer(timeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isOn else { return }
                self.refreshState()
            }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Reads the real system state (no admin needed). Runs `pmset` off the main thread, so
    /// the menu bar never stalls on it, and only publishes when something actually changed.
    func refreshState() {
        guard !isBusy, !previewing else { return }
        let started = generation
        Task.detached(priority: .utility) {
            let on = Self.sleepDisabled()
            await MainActor.run {
                guard started == self.generation, !self.isBusy else { return }
                self.apply(on)
            }
        }
    }

    private func apply(_ on: Bool) {
        if isOn != on { isOn = on }
        if !on, mode != nil || endsAt != nil {
            mode = nil
            endsAt = nil
            UserDefaults.standard.removeObject(forKey: modeKey)
            UserDefaults.standard.removeObject(forKey: endKey)
        }
    }

    /// Tapping the active option turns Stay Awake off; any other option (re)starts it.
    func select(_ choice: Mode) {
        if isOn && mode == choice { stop() } else { start(choice) }
    }

    func start(_ choice: Mode) {
        let argument = choice.seconds.map(String.init) ?? "battery"
        run(["start", argument]) { [weak self] ok in
            guard let self, ok else { return }
            self.mode = choice
            self.endsAt = choice.seconds.map { Date().addingTimeInterval(TimeInterval($0)) }
            UserDefaults.standard.set(choice.rawValue, forKey: self.modeKey)
            UserDefaults.standard.set(self.endsAt?.timeIntervalSince1970 ?? 0, forKey: self.endKey)
        }
    }

    /// For rendered previews only: looks on, without touching the Mac.
    func previewOn(_ choice: Mode) {
        previewing = true
        isOn = true
        mode = choice
        endsAt = choice.seconds.map { Date().addingTimeInterval(TimeInterval($0) - 125) }
    }

    func stop() {
        run(["stop"]) { _ in }
    }

    private func run(_ arguments: [String], completion: @escaping (Bool) -> Void) {
        guard let bundled = Bundle.main.path(forResource: "awake", ofType: "sh") else {
            error = "awake.sh missing from the app"
            return
        }
        isBusy = true
        error = nil
        Task.detached {
            // Silent path: the root-owned helper the one-time setup installed.
            let ok = PrivilegedHelper.runWithoutPassword([PrivilegedHelper.awakeHelper] + arguments)
                || PrivilegedHelper.runAsRoot(["/bin/sh", bundled] + arguments)
            let on = Self.sleepDisabled()
            await MainActor.run {
                self.generation += 1
                self.isBusy = false
                if !ok { self.error = "Cancelled — Stay Awake not changed" }
                completion(ok)
                self.apply(on)
            }
        }
    }

    nonisolated static func sleepDisabled() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        process.waitUntilExit()
        return text.split(separator: "\n").contains { line in
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            return parts.first == "SleepDisabled" && parts.last == "1"
        }
    }

}
