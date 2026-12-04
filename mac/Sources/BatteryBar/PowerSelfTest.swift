import Foundation

/// `Batty --selftest-power`: checks the per-app power logic with made-up readings, then
/// (with `--live`) samples this Mac for a few seconds and prints what it finds.
enum PowerSelfTest {
    private static var failures = 0

    private static func check(_ ok: Bool, _ what: String) {
        print((ok ? "PASS  " : "FAIL  ") + what)
        if !ok { failures += 1 }
    }

    private static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private static let appA = AppGroup(id: "/Applications/A.app", name: "A", path: "/Applications/A.app")
    private static let appB = AppGroup(id: "/Applications/B.app", name: "B", path: "/Applications/B.app")
    private static let me = AppGroup(id: "/Applications/Batty.app", name: "Batty", path: "/Applications/Batty.app")

    /// A reading `seconds` after t0. `joules`/`gpu` are cumulative totals per pid (pid 1 = A, 2 = B, 3 = Batty).
    private static func reading(at seconds: Double, joules: [pid_t: Double], gpu: [pid_t: Double] = [:],
                                gpuUtilization: Int? = nil, systemMilliwatts: Double = 15_000,
                                onBattery: Bool = true, quit: [pid_t] = [],
                                accumulator: UInt64? = nil, loadNowWatts: Double? = nil) -> PowerReading {
        let samples = Int(seconds / 15)   // the gauge ticks about every 15 s
        var groups: [pid_t: AppGroup] = [1: appA, 2: appB, 3: me]
        quit.forEach { groups[$0] = nil }   // a process that's no longer running
        return PowerReading(
            time: t0.addingTimeInterval(seconds),
            energyNJ: joules.filter { !quit.contains($0.key) }.mapValues { UInt64(min($0 * 1e9, 1.8e19)) },
            gpuNS: gpu.mapValues { UInt64(min($0 * 1e9, 1.8e19)) },
            gpuUtilization: gpuUtilization,
            loadAccumulator: accumulator ?? UInt64(systemMilliwatts * Double(samples)),
            loadCount: UInt64(samples),
            loadNowWatts: loadNowWatts ?? systemMilliwatts / 1000,
            onBattery: onBattery,
            batteryWh: 80,
            groups: groups
        )
    }

    static func run(live: Bool) -> Int32 {
        // 1. Watts, whole-system load and the share of the drain.
        var tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0, 2: 0]))
        tracker.ingest(reading(at: 60, joules: [1: 240, 2: 30]))           // A: 4 W, B: 0.5 W
        var snap = tracker.snapshot
        check(abs((snap.apps.first?.watts ?? 0) - 4.0) < 0.01, "an app's watts are its energy over the window (4 W)")
        check(snap.apps.first?.name == "A", "the busiest app is first")
        check(abs((snap.systemWatts ?? 0) - 15.0) < 0.1, "system load comes from the battery gauge (15 W)")
        check(abs((snap.everythingElseWatts ?? 0) - 10.5) < 0.2, "everything else = system minus apps (10.5 W)")
        check(snap.heavy?.name == "A", "4 W is heavy")
        check(abs((snap.heavy?.drainShare ?? 0) - 4.0 / 15.0) < 0.01, "its share of the drain is 4/15")
        check(snap.available, "energy counts as available")

        // 2. Hysteresis: heavy at 3 W, stays at 2.5 W, drops under 2 W, needs 3 W again to return.
        tracker = AppPowerTracker()
        var now = 0.0, total = 0.0
        func step(_ watts: Double) -> HeavyApp? {
            tracker.ingest(reading(at: now, joules: [1: total]))   // baseline-style first call handled below
            return tracker.snapshot.heavy
        }
        tracker.ingest(reading(at: now, joules: [1: 0]))
        func window(_ watts: Double) -> HeavyApp? {
            now += 200; total += watts * 200      // 200 s apart: each window replaces the last
            tracker.ingest(reading(at: now, joules: [1: total]))
            return tracker.snapshot.heavy
        }
        _ = step
        check(window(4.0) != nil, "hysteresis: 4 W becomes heavy")
        check(window(2.5) != nil, "hysteresis: 2.5 W stays heavy once heavy")
        check(window(1.5) == nil, "hysteresis: 1.5 W clears it")
        check(window(2.5) == nil, "hysteresis: 2.5 W alone doesn't bring it back")
        check(window(3.2) != nil, "hysteresis: 3.2 W does")

        // 3. A single burst doesn't make an app heavy: the average over the window counts.
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0]))
        tracker.ingest(reading(at: 100, joules: [1: 0.5 * 100]))          // 0.5 W for 100 s
        tracker.ingest(reading(at: 110, joules: [1: 50 + 10 * 5]))        // then 5 W for 10 s
        check(tracker.snapshot.heavy == nil, "a 10 s burst after calm is averaged out (0.9 W)")

        // 4. Recycled pid: its counter goes backwards, so the new process's energy is its own.
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 1000]))
        tracker.ingest(reading(at: 100, joules: [1: 200]))                 // new process: 200 J in 100 s
        check(abs((tracker.snapshot.apps.first?.watts ?? 0) - 2.0) < 0.01, "a recycled pid isn't counted as negative or huge")

        // 5. Since-unplugged: accumulates on battery, starts over after plugging in.
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0]))
        tracker.ingest(reading(at: 100, joules: [1: 360]))                 // 360 J = 0.1 Wh
        check(abs((tracker.snapshot.apps.first?.usedWh ?? 0) - 0.1) < 0.001, "energy since unplugged adds up (0.1 Wh)")
        check(tracker.snapshot.since != nil, "it remembers when the unplugged period began")
        tracker.ingest(reading(at: 200, joules: [1: 720], onBattery: false))
        check(tracker.snapshot.apps.first?.usedWh == 0 && tracker.snapshot.since == nil, "plugging in starts the count over")

        // 6. Graphics: a busy GPU with one app behind it is heavy even with little CPU use.
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0, 2: 0], gpu: [1: 0, 2: 0]))
        tracker.ingest(reading(at: 100, joules: [1: 40, 2: 20], gpu: [1: 70, 2: 5], gpuUtilization: 80))
        snap = tracker.snapshot
        check(snap.heavy?.name == "A" && snap.heavy?.hitsGPU == true, "an app using 70% of a busy GPU is heavy")
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0], gpu: [1: 0]))
        tracker.ingest(reading(at: 100, joules: [1: 40], gpu: [1: 70], gpuUtilization: 10))
        check(tracker.snapshot.heavy == nil, "…but not when the GPU as a whole is idle")

        // 7. Batty never accuses itself.
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [3: 0]), selfID: me.id)
        tracker.ingest(reading(at: 100, joules: [3: 900]), selfID: me.id)   // 9 W
        check(tracker.snapshot.heavy == nil, "the app itself is never called out")

        // 8. No energy anywhere (Intel Macs): nothing is claimed.
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0]))
        tracker.ingest(reading(at: 100, joules: [1: 0]))
        check(!tracker.snapshot.available && tracker.snapshot.apps.isEmpty, "no energy data means the feature stays hidden")

        // 8b. Quitting a heavy app clears the alert at the next reading, though the average remembers it.
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0, 2: 0]))
        tracker.ingest(reading(at: 60, joules: [1: 300, 2: 30]))            // A: 5 W
        check(tracker.snapshot.heavy?.name == "A", "quit: A is heavy while it runs")
        tracker.ingest(reading(at: 70, joules: [1: 300, 2: 35], quit: [1]))  // A has exited
        check(tracker.snapshot.heavy == nil, "quit: the alert clears as soon as A is gone")
        check(!tracker.snapshot.apps.contains { $0.name == "A" }, "quit: and A drops off the list")
        check((tracker.snapshot.appsWatts) > 2, "quit: its energy still counts in the window's total")

        // 10. A glitch in the battery gauge or a process counter must never become a figure.
        //     (The Mac once showed "1202275957533028 W" for Screen & everything else.)
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0]))
        //     a negative load read as unsigned (about 1.8e16 W), with no new gauge tick to average:
        tracker.ingest(reading(at: 10, joules: [1: 10], loadNowWatts: 1.8446744073709552e16))
        check(tracker.snapshot.systemWatts == nil && tracker.snapshot.everythingElseWatts == nil,
              "glitch: an impossible instant load is ignored, not averaged in")
        tracker.ingest(reading(at: 70, joules: [1: 70]))
        check(abs((tracker.snapshot.systemWatts ?? 0) - 15) < 0.5,
              "glitch: the next normal readings give the normal figure at once (15 W)")

        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0]))
        //     the accumulator jumps by 9e18 with only four new ticks:
        tracker.ingest(reading(at: 60, joules: [1: 60], accumulator: 9_000_000_000_000_000_000))
        check(abs((tracker.snapshot.systemWatts ?? 0) - 15) < 0.5,
              "glitch: an impossible gauge average falls back to the instant reading (15 W)")

        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0, 2: 0]))
        //     a process counter that jumps to a ridiculous value:
        tracker.ingest(reading(at: 60, joules: [1: 1e15, 2: 30]))
        check(!tracker.snapshot.apps.contains { $0.watts > 300 } && tracker.snapshot.heavy?.name != "A",
              "glitch: an impossible per-app figure is dropped, not listed or called out")
        check(tracker.snapshot.appsWatts < 300, "glitch: and doesn't poison the total either")

        //     the conversion itself: negatives, zero and absurd values are no figure at all.
        check(AppPowerTracker.plausibleSystemWatts(milliwatts: 15_000) == 15, "gauge: 15000 mW is 15 W")
        check(AppPowerTracker.plausibleSystemWatts(milliwatts: -1) == nil, "gauge: a negative load (-1) is no figure")
        check(AppPowerTracker.plausibleSystemWatts(milliwatts: 0) == nil, "gauge: zero is no figure")
        check(AppPowerTracker.plausibleSystemWatts(milliwatts: 5_000_000) == nil, "gauge: 5000 W is no figure")
        //     and a glitch is reported (with its numbers) for the log, once.
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0]))
        tracker.ingest(reading(at: 10, joules: [1: 10], loadNowWatts: 1.8e16))
        check(tracker.takeRejections().count == 1 && tracker.takeRejections().isEmpty, "glitch: it's logged once, then cleared")

        // 9. Parsing "pid 407, WindowServer" and app grouping.
        check(PowerScanner.pid(fromCreator: "pid 407, WindowServer") == 407, "graphics client names give the pid")
        check(PowerScanner.pid(fromCreator: "something else") == nil, "…and junk gives none")

        // 11. The desktop widget stays current; it may only lag when the Mac is nearly out of battery.
        check(!WidgetPolicy.isSuperLimited(percent: 84, onBattery: true), "widget: a healthy battery is never limited")
        check(!WidgetPolicy.isSuperLimited(percent: 5, onBattery: false), "widget: charging is never limited, even at 5%")
        check(!WidgetPolicy.isSuperLimited(percent: 11, onBattery: true), "widget: 11% on battery is still fully current")
        check(WidgetPolicy.isSuperLimited(percent: 10, onBattery: true), "widget: 10% on battery is limited")
        check(WidgetPolicy.isSuperLimited(percent: 3, onBattery: true), "widget: 3% on battery is limited")
        check(!WidgetPolicy.isSuperLimited(percent: nil, onBattery: true), "widget: an unknown level is never limited")
        check(WidgetPolicy.reloadDelay(limited: false) <= 15, "widget: a change reaches it within 15 seconds")
        check(WidgetPolicy.fallbackSeconds(limited: false) <= 300, "widget: it asks again within 5 minutes anyway")
        check(WidgetPolicy.reloadDelay(limited: true) > WidgetPolicy.reloadDelay(limited: false)
              && WidgetPolicy.fallbackSeconds(limited: true) > WidgetPolicy.fallbackSeconds(limited: false),
              "widget: limited mode really is slower")

        if live { runLive() }
        print(failures == 0 ? "\nall passed" : "\n\(failures) FAILED")
        return failures == 0 ? 0 : 1
    }

    private static func runLive() {
        print("\nLive: sampling this Mac for 6 seconds…")
        var tracker = AppPowerTracker()
        tracker.ingest(PowerScanner.read())
        Thread.sleep(forTimeInterval: 6)
        tracker.ingest(PowerScanner.read())
        let snap = tracker.snapshot
        print(String(format: "apps total %.2f W, whole Mac %@, GPU %@, on battery: %@",
                     snap.appsWatts,
                     snap.systemWatts.map { String(format: "%.1f W", $0) } ?? "?",
                     snap.gpuUtilization.map { "\($0)%" } ?? "?",
                     snap.onBattery ? "yes" : "no"))
        for app in snap.apps.prefix(8) {
            print(String(format: "  %6.2f W  gpu %3.0f%%  %@", app.watts, app.gpuBusy * 100, app.name))
        }
        if let heavy = snap.heavy { print("HEAVY: \(heavy.name) \(String(format: "%.1f W", heavy.watts))") }
        if let wh = snap.batteryWh { print(String(format: "battery holds %.1f Wh", wh)) }
    }
}
