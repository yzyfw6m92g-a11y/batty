import AppKit
import FanCore
import Foundation

/// The Mac's fans: what they're doing, and how the user wants them run.
///
/// Reading speeds and temperatures needs nothing special. Setting a speed needs root, so that part
/// is done by a small helper (`batron-fan`) that also keeps watch: it hands the fans back to macOS
/// when Batron quits, when the Mac gets too hot, or when told to.
@MainActor
final class FanController: ObservableObject {
    enum Choice: String, CaseIterable, Identifiable {
        case auto, constant, sensor, fullBlast
        var id: String { rawValue }

        var title: String {
            switch self {
            case .auto: return "Auto"
            case .constant: return "Constant"
            case .sensor: return "Sensor"
            case .fullBlast: return "Full blast"
            }
        }
    }

    /// False on a Mac with no fans: then there is no fan button at all.
    let available: Bool
    @Published private(set) var fans: [FanInfo] = []
    @Published private(set) var temperatures: [FanSensor: Double] = [:]
    /// What Batron is holding the fans to right now.
    @Published private(set) var choice: Choice = .auto
    @Published var rpm: Double
    @Published var sensor: FanSensor
    @Published var startDegrees: Double
    @Published var fullDegrees: Double
    /// A change is on its way to the fans. Normally a tenth of a second; `isBusy` only turns true
    /// when it takes long enough to be worth showing (the password prompt, the first time).
    private var inFlight = false
    private var again = false
    @Published private(set) var isBusy = false
    /// The last choice the fans really took: where to go back to if a change fails.
    private var applied: Choice = .auto
    @Published private(set) var error: String?
    /// Another fan app is running: two programs setting the same fans undo each other.
    @Published private(set) var otherFanApp: String?
    /// The helper's heat guard is running the fans faster than asked: how hard, 1 to 5 (0 = it isn't).
    @Published private(set) var guardLevel = 0
    /// When the fans were last taken back after slipping away, so that isn't tried for ever.
    private var retakes: [Date] = []

    private let hardware: FanHardware?
    /// The controller isn't safe to use from two threads at once: all reads go through here.
    private let queue = DispatchQueue(label: "batron.fans", qos: .utility)
    private var timer: Timer?
    private var watching = false
    private var wakeObserver: NSObjectProtocol?
    /// Bumped whenever a change is sent, so a reading taken before or during it isn't judged as if
    /// it came after (switching modes lets go of the fans for a moment).
    private var generation = 0
    private var lastApplied = Date.distantPast
    private var unheldReadings = 0
    private let defaults = UserDefaults.standard

    init() {
        hardware = FanHardware()
        hardware?.sensorCache = "/var/run/batron-fan.sensors"   // the helper's list, when it has made one
        available = hardware != nil
        rpm = defaults.object(forKey: "fan.rpm") as? Double ?? 3000
        let saved = (defaults.string(forKey: "fan.sensor")).flatMap(FanSensor.init(rawValue:)) ?? .enclosure
        sensor = saved
        let start = defaults.object(forKey: "fan.start") as? Double ?? saved.suggested.start
        let full = defaults.object(forKey: "fan.full") as? Double ?? saved.suggested.full
        let valid = FanRules.validCurve(saved, start: start, full: full)
        startDegrees = valid ? start : saved.suggested.start
        fullDegrees = valid ? full : saved.suggested.full
    }

    /// The slowest and fastest any fan can go: the range of the constant-speed slider.
    var rpmRange: ClosedRange<Double> {
        let low = fans.map(\.minimum).min() ?? 1200, high = fans.map(\.maximum).max() ?? 6000
        return low < high ? low...high : 1200...6000
    }

    /// Batron is making the fans do more than their slowest right now: its constant speed, its
    /// curve having stepped up, full blast or the heat guard. This is what lights the fan button;
    /// a mode that is on but has the fans idling stays as quiet to the eye as it is to the ear.
    var working: Bool {
        if let previewWorking { return previewWorking }
        return choice != .auto && fans.contains(where: FanRules.working)
    }
    private var previewWorking: Bool?
    /// Preview hook.
    func preview(working: Bool) { previewWorking = working }

    /// Fans held by something, but not by Batron.
    var heldByOther: Bool { choice == .auto && fans.contains(where: \.forced) }

    private var mode: FanMode {
        switch choice {
        case .auto: return .auto
        case .constant: return .constant(rpm: rpm)
        case .sensor: return .sensor(sensor, start: startDegrees, full: fullDegrees)
        case .fullBlast: return .fullBlast
        }
    }

    // MARK: Keeping up to date

    /// At launch: pick up where it was left, but only if that needs no password prompt.
    func start() {
        guard available else { return }
        refresh()
        if let saved = defaults.string(forKey: "fan.choice").flatMap(Choice.init(rawValue:)), saved != .auto {
            choice = saved
            apply(allowPrompt: false)
        }
        // Sleep hands the fans back to macOS: take them again on wake.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.choice != .auto else { return }
                self.apply(allowPrompt: false)
            }
        }
        schedule()
    }

    /// The panel is open (true) or closed: read the fans often only while someone is looking.
    func setWatching(_ on: Bool) {
        guard available, watching != on else { return }
        watching = on
        schedule()
        if on { refresh() }
    }

    private func schedule() {
        timer?.invalidate()
        timer = nil
        // Closed and on auto there is nothing to show or check.
        guard watching || choice != .auto else { return }
        let timer = Timer(timeInterval: watching ? 1 : 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        timer.tolerance = watching ? 0.1 : 5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func refresh() {
        guard let hardware else { return }
        let started = generation
        queue.async { [weak self] in
            let fans = hardware.fans()
            var temperatures: [FanSensor: Double] = [:]
            for sensor in FanSensor.allCases { temperatures[sensor] = hardware.temperature(sensor) }
            let other = Self.runningFanApp()
            let guardLevel = (try? String(contentsOfFile: "/var/run/batron-fan.guard", encoding: .utf8))
                .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
            DispatchQueue.main.async {
                guard let self else { return }
                let level = self.choice == .auto || self.choice == .fullBlast ? 0 : min(5, max(0, guardLevel))
                if self.guardLevel != level { self.guardLevel = level }
                if self.fans != fans { self.fans = fans }
                if self.temperatures != temperatures { self.temperatures = temperatures }
                if self.otherFanApp != other { self.otherFanApp = other }
                // The helper let go (the Mac got too hot, or it was stopped): say so, don't pretend.
                // Only on readings taken well after the last change, and twice in a row: one taken
                // while modes were being switched shows the fans free for a moment.
                let settled = started == self.generation && !self.inFlight && Date().timeIntervalSince(self.lastApplied) > 6
                if self.choice != .auto, settled, !fans.isEmpty, !fans.contains(where: \.forced) {
                    self.unheldReadings += 1
                    if self.unheldReadings >= 2 {
                        self.unheldReadings = 0
                        // They slipped away (sleep, or the helper stopped): take them back, quietly,
                        // twice in five minutes at most. Only then is the choice given up.
                        let now = Date()
                        self.retakes.removeAll { now.timeIntervalSince($0) > 300 }
                        if self.retakes.count < 2 {
                            self.retakes.append(now)
                            self.apply(allowPrompt: false)
                            return
                        }
                        self.setChoice(.auto)
                        self.error = "The fans went back to automatic"
                        // Make sure nothing of ours is left holding them.
                        Task.detached { _ = PrivilegedHelper.runFan(["auto"], allowPrompt: false) }
                    }
                } else if settled || self.choice == .auto {
                    self.unheldReadings = 0
                }
            }
        }
    }

    private nonisolated static func runningFanApp() -> String? {
        let known = ["com.crystalidea.macsfancontrol": "Macs Fan Control", "com.eidac.smcFanControl2": "smcFanControl",
                     "com.tunabellysoftware.tgpro": "TG Pro"]
        return NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier.flatMap { known[$0] } }.first
    }

    /// For rendered previews only: looks chosen, without touching the fans.
    func preview(_ value: Choice) { choice = value }
    /// Preview hook: pretend a sensor reads this, to check how the card copes with big numbers.
    func preview(_ sensor: FanSensor, reads value: Double) { temperatures[sensor] = value }

    // MARK: Changing it

    /// Tapping the active choice again goes back to automatic (as with Stay Awake).
    func select(_ wanted: Choice) {
        let previous = choice
        let new: Choice = wanted == choice ? .auto : wanted
        // Auto while already on auto still means something when the fans are held (a keeper of ours
        // left behind): let go of them.
        guard new != previous || (new == .auto && fans.contains(where: \.forced)) else { return }
        setChoice(new)
        apply(allowPrompt: true)
    }

    /// Sensors this Mac really has (before the first reading: all of them).
    var sensors: [FanSensor] {
        temperatures.isEmpty ? FanSensor.allCases : FanSensor.allCases.filter { temperatures[$0] != nil }
    }

    /// Another sensor to follow: its temperatures are a different world (a case at 40° is warm, a
    /// processor at 40° is idle), so the range starts over at that sensor's own.
    func follow(_ new: FanSensor) {
        guard new != sensor else { return }
        sensor = new
        startDegrees = new.suggested.start
        fullDegrees = new.suggested.full
        settingsChanged()
    }

    /// "My lap is too hot" (cooler: the fans come in 2° earlier) or "too noisy" (2° later), without
    /// having to think in degrees. The whole range moves, so the fans' behaviour keeps its shape.
    func nudge(cooler: Bool) {
        let step = cooler ? -sensor.nudge : sensor.nudge
        let start = min(sensor.startRange.upperBound, max(sensor.startRange.lowerBound, startDegrees + step))
        let full = min(sensor.fullRange.upperBound, max(sensor.fullRange.lowerBound, fullDegrees + step))
        guard FanRules.validCurve(sensor, start: start, full: full), start != startDegrees || full != fullDegrees else { return }
        startDegrees = start
        fullDegrees = full
        settingsChanged()
    }

    /// Whether a nudge that way still has room.
    func canNudge(cooler: Bool) -> Bool {
        let step = cooler ? -sensor.nudge : sensor.nudge
        return FanRules.validCurve(sensor, start: startDegrees + step, full: fullDegrees + step)
    }

    /// The speed or the sensor settings changed: save them, and send them if that mode is on.
    func settingsChanged() {
        if fullDegrees - startDegrees < FanRules.minimumSpread {
            fullDegrees = min(sensor.fullRange.upperBound, startDegrees + FanRules.minimumSpread)
            startDegrees = min(startDegrees, fullDegrees - FanRules.minimumSpread)
        }
        defaults.set(rpm, forKey: "fan.rpm")
        defaults.set(sensor.rawValue, forKey: "fan.sensor")
        defaults.set(startDegrees, forKey: "fan.start")
        defaults.set(fullDegrees, forKey: "fan.full")
        if choice == .constant || choice == .sensor { apply(allowPrompt: true) }
    }

    /// Batron is quitting: give the fans back (the helper would within seconds anyway).
    func releaseForQuit() {
        guard available, choice != .auto else { return }
        _ = PrivilegedHelper.runFan(["auto"], allowPrompt: false)
    }

    private func setChoice(_ value: Choice) {
        choice = value
        defaults.set(value.rawValue, forKey: "fan.choice")
        schedule()
    }

    /// Sends the current choice to the helper. Changes made while one is on its way aren't queued
    /// one by one: when it lands, the newest is sent. If it fails (the password prompt was
    /// cancelled, the fans refused), the choice goes back to what the fans last took.
    private func apply(allowPrompt: Bool) {
        guard !inFlight else { again = true; return }
        let mode = self.mode
        let sent = choice
        let arguments = mode == .auto ? ["auto"] : ["hold", String(ProcessInfo.processInfo.processIdentifier)] + mode.arguments
        inFlight = true
        error = nil
        generation += 1
        let round = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.inFlight, self.generation == round else { return }
            self.isBusy = true
        }
        Task.detached(priority: .userInitiated) {
            let ok = PrivilegedHelper.runFan(arguments, allowPrompt: allowPrompt)
            await MainActor.run {
                self.inFlight = false
                self.isBusy = false
                self.generation += 1
                self.lastApplied = Date()
                self.unheldReadings = 0
                if ok {
                    self.applied = sent
                } else {
                    self.again = false
                    self.setChoice(self.applied)
                    if allowPrompt { self.error = "The fans weren't changed" }
                }
                if self.again {
                    self.again = false
                    self.apply(allowPrompt: allowPrompt)
                    return
                }
                // Show the new target at once, and the fans picking up speed.
                self.refresh()
                for delay in [0.25, 0.6] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.refresh() }
                }
            }
        }
    }
}
