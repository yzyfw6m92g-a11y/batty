import AppKit
import Foundation
import WidgetKit

/// How often the desktop widget is brought up to date.
///
/// It's kept current within seconds of any change you can see. The one time it's allowed to lag
/// is when the Mac itself is nearly out of battery: then every reload is spread out to save power.
enum WidgetPolicy {
    /// On battery and at or under this level.
    static let lowBatteryPercent = 10

    static func isSuperLimited(percent: Int?, onBattery: Bool) -> Bool {
        onBattery && (percent ?? 100) <= lowBatteryPercent
    }

    /// After a visible change, wait this long (so a burst of changes is one reload).
    static func reloadDelay(limited: Bool) -> TimeInterval { limited ? 300 : 12 }

    /// If nothing changes, the widget still asks again after this long (it's told in /status).
    static func fallbackSeconds(limited: Bool) -> Int { limited ? 1800 : 300 }
}

/// Notices when macOS has stopped reloading the widget, and fixes it.
///
/// What goes wrong: after Batron is updated in place (a new build number), macOS's app registry can
/// still describe the old widget, and WidgetKit then rejects every reload ("Bundle version did not
/// match"). The widget stays frozen; it doesn't recover by itself. Re-registering the app cures it.
@MainActor
final class WidgetHealth {
    private let seenKey = "widgetSeen"
    private var lastFetch = Date.distantPast
    private var lastWake = Date.distantPast
    private var lastRepair = Date.distantPast
    private var misses = 0

    /// How long after asking for a reload to look for the widget's answer (a healthy reload takes
    /// about a second), and how many unanswered requests in a row count as stuck.
    /// (Tests shorten the wait: BATRON_WIDGET_CHECK_SECONDS.)
    private let checkDelay: TimeInterval
    private let missesNeeded = 2
    /// Repairs are cheap but not free: never more often than this.
    private let repairEvery: TimeInterval = 30 * 60

    /// Called after a repair, to ask for a fresh reload.
    var reload: (() -> Void)?

    init() {
        checkDelay = ProcessInfo.processInfo.environment["BATRON_WIDGET_CHECK_SECONDS"].flatMap(TimeInterval.init) ?? 45
    }

    /// The widget just fetched /status: it is alive and reloading.
    func noteFetch() {
        lastFetch = Date()
        misses = 0
        UserDefaults.standard.set(true, forKey: seenKey)
    }

    func noteWake() { lastWake = Date() }

    /// Right before asking WidgetKit to reload: look for the answer a little later.
    func willReload() {
        let asked = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + checkDelay) { [weak self] in self?.check(since: asked) }
    }

    private func check(since asked: Date) {
        // No widget has ever fetched from this app: nothing is placed, so nothing to watch.
        guard UserDefaults.standard.bool(forKey: seenKey) else { return }
        // Just woke or unlocked: macOS reloads widgets a little later, not a fault.
        guard Date().timeIntervalSince(lastWake) > 600 else { return }
        if lastFetch >= asked { misses = 0; return }
        misses += 1
        if misses >= missesNeeded { repair() }
    }

    /// Re-registers Batron with macOS and restarts the widget's process.
    func repair(force: Bool = false) {
        guard force || Date().timeIntervalSince(lastRepair) >= repairEvery else { return }
        lastRepair = Date()
        misses = 0
        Diagnostics.log("the desktop widget isn't reloading; re-registering with macOS")
        DispatchQueue.global(qos: .utility).async {
            for line in Self.reRegister() { Diagnostics.log(line) }
            Self.run("/usr/bin/pkill", ["-f", "BatteryWidget.appex"])   // macOS starts a fresh one
            // macOS ignores reload requests for a moment while it takes the widget back in, so ask
            // again a few times rather than once.
            for delay in [2.0, 30.0, 90.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    MainActor.assumeIsolated { self?.reload?() }
                }
            }
        }
    }

    /// Done at every launch from /Applications: an update that landed without the registry noticing
    /// (dragged in, replaced while closed) is put right before the widget is asked for anything.
    func tidyAtLaunch() {
        guard Bundle.main.bundlePath.hasPrefix("/Applications/") else { return }
        DispatchQueue.global(qos: .utility).async {
            for line in Self.reRegister() { Diagnostics.log("at launch: " + line) }
        }
    }

    // MARK: - The registry

    private nonisolated static let lsregister =
        "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

    /// Registers the running copy of Batron with macOS afresh, so its record matches what is on disk
    /// (the new build number). Returns what it did.
    nonisolated static func reRegister(bundleURL: URL = Bundle.main.bundleURL) -> [String] {
        guard FileManager.default.isExecutableFile(atPath: lsregister) else { return ["lsregister not found"] }
        let status = run(lsregister, ["-f", "-R", "-trusted", bundleURL.path])
        return [status == 0 ? "registered \(bundleURL.path)" : "couldn't register \(bundleURL.path) (status \(status))"]
    }

    @discardableResult
    private nonisolated static func run(_ tool: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }
}
