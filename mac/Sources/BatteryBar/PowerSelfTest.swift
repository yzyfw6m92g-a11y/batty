import FanCore
import Foundation

/// `Batron --selftest-power`: checks the per-app power logic with made-up readings, then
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
    private static let me = AppGroup(id: "/Applications/Batron.app", name: "Batron", path: "/Applications/Batron.app")

    /// A reading `seconds` after t0. `joules`/`gpu` are cumulative totals per pid (pid 1 = A, 2 = B, 3 = Batron).
    /// The battery's charge counter falls by this many mAh per joule at the test's 12 V.
    private static let mAhPerJoule = 1 / (12 * 3.6)

    private static func reading(at seconds: Double, joules: [pid_t: Double], gpu: [pid_t: Double] = [:],
                                gpuUtilization: Int? = nil, systemMilliwatts: Double = 15_000,
                                onBattery: Bool = true, quit: [pid_t] = [],
                                charge: Double? = nil, chargeKnown: Bool = true, loadNowWatts: Double? = nil,
                                gaugeKnown: Bool = true, chip: ChipEnergy? = nil,
                                cpu: [pid_t: Double] = [:], children: [pid_t: Double] = [:],
                                parents: [pid_t: pid_t] = [:], extraGroups: [pid_t: AppGroup] = [:]) -> PowerReading {
        var groups: [pid_t: AppGroup] = [1: appA, 2: appB, 3: me]
        extraGroups.forEach { groups[$0.key] = $0.value }
        quit.forEach { groups[$0] = nil }   // a process that's no longer running
        return PowerReading(
            time: t0.addingTimeInterval(seconds),
            energyNJ: joules.filter { !quit.contains($0.key) }.mapValues { UInt64(min($0 * 1e9, 1.8e19)) },
            gpuNS: gpu.mapValues { UInt64(min($0 * 1e9, 1.8e19)) },
            gpuUtilization: gpuUtilization,
            // A steady draw: the charge counter falls in step with it (10 000 mAh at t0).
            chargeMilliampHours: gaugeKnown && chargeKnown && onBattery
                ? (charge ?? 10_000 - systemMilliwatts / 1000 * seconds * mAhPerJoule) : nil,
            batteryMillivolts: gaugeKnown ? 12_000 : nil,
            loadNowWatts: gaugeKnown ? (loadNowWatts ?? systemMilliwatts / 1000) : nil,
            onBattery: onBattery,
            batteryWh: 80,
            groups: groups,
            chip: chip,
            cpuSeconds: cpu, childSeconds: children, parents: parents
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
        tracker.ingest(reading(at: 110, joules: [1: 100.0]))        // then 5 W for 10 s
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

        // 7. Batron never accuses itself.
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
        tracker.ingest(reading(at: 10, joules: [1: 10], chargeKnown: false, loadNowWatts: 1.8446744073709552e16))
        check(tracker.snapshot.systemWatts == nil && tracker.snapshot.everythingElseWatts == nil,
              "glitch: an impossible instant load is ignored, not averaged in")
        tracker.ingest(reading(at: 70, joules: [1: 70]))
        check(abs((tracker.snapshot.systemWatts ?? 0) - 15) < 0.5,
              "glitch: the next normal readings give the normal figure at once (15 W)")

        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0]))
        //     the charge counter drops by an impossible amount, or rises while on battery (recalibration):
        tracker.ingest(reading(at: 60, joules: [1: 60], charge: 10_000 - 1e9))
        check(abs((tracker.snapshot.systemWatts ?? 0) - 15) < 0.5,
              "glitch: an impossible charge drop falls back to the instant reading (15 W)")
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0]))
        tracker.ingest(reading(at: 60, joules: [1: 60], charge: 10_400))
        check(abs((tracker.snapshot.systemWatts ?? 0) - 15) < 0.5 && tracker.takeRejections().count == 1,
              "glitch: a charge counter that rises on battery is logged and the instant reading used")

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
        tracker.ingest(reading(at: 10, joules: [1: 10], chargeKnown: false, loadNowWatts: 1.8e16))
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

        // 12. Plugged in, the gauge's "load" counts the power going into the battery too: a Mac using about
        //     15 W while charging at 38 W read 80 W on a 73 W adapter. No figure beats a wrong one.
        check(abs((AppPowerTracker.wholeMacWatts(onBattery: true, batteryMillivolts: 10_800, batteryMilliamps: -5_565,
                                                 adapterMilliwatts: nil) ?? 0) - 60.1) < 0.05,
              "on battery: volts x amps, so a 60 W build reads 60 W (the gauge's own 16-bit load read -5.4 W)")
        check(AppPowerTracker.wholeMacWatts(onBattery: true, batteryMillivolts: 12_000, batteryMilliamps: 300,
                                            adapterMilliwatts: nil) == nil, "on battery but current flowing in: no figure")
        check(AppPowerTracker.wholeMacWatts(onBattery: false, batteryMillivolts: 12_700, batteryMilliamps: 3035,
                                            adapterMilliwatts: 53_753) == nil, "plugged in and charging: no whole-Mac figure")
        check(AppPowerTracker.wholeMacWatts(onBattery: false, batteryMillivolts: 12_700, batteryMilliamps: 20,
                                            adapterMilliwatts: 12_400) == 12.4, "plugged in, battery idle: the adapter's output is the draw")
        check(AppPowerTracker.wholeMacWatts(onBattery: false, batteryMillivolts: 12_700, batteryMilliamps: nil,
                                            adapterMilliwatts: 12_400) == nil, "plugged in, battery current unknown: no figure")
        check(AppPowerTracker.wholeMacWatts(onBattery: false, batteryMillivolts: 12_700, batteryMilliamps: 0,
                                            adapterMilliwatts: 9_000_000) == nil, "plugged in: an impossible adapter figure is dropped")
        //     The charge counter gives exact averages: 60 W for a minute is 60 W, whatever the instant reading said.
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0], charge: 9_000, loadNowWatts: 20))
        tracker.ingest(reading(at: 60, joules: [1: 60], charge: 9_000 - 60 * 60 * mAhPerJoule, loadNowWatts: 20))
        check(abs((tracker.snapshot.systemWatts ?? 0) - 60) < 0.01, "on battery: the window's energy is the charge that left (60 W)")
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0], onBattery: false, gaugeKnown: false))
        tracker.ingest(reading(at: 60, joules: [1: 180], onBattery: false, gaugeKnown: false))
        check(tracker.snapshot.systemWatts == nil && tracker.snapshot.everythingElseWatts == nil,
              "charging: no system figure, so no 'everything else' row")
        check(abs((tracker.snapshot.apps.first?.watts ?? 0) - 3.0) < 0.01, "charging: the apps are still measured (3 W)")
        //     Unplugging: the gauge lags the change, so for a minute no figure is used; then the instant load
        //     (the earlier reading had no gauge counters) and later the counters take over.
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0], onBattery: false, gaugeKnown: false))
        tracker.ingest(reading(at: 60, joules: [1: 60], systemMilliwatts: 15_000))
        check(tracker.snapshot.systemWatts == nil, "just unplugged: no system figure yet (the gauge hasn't caught up)")
        tracker.ingest(reading(at: 120, joules: [1: 120], systemMilliwatts: 15_000))
        check(tracker.snapshot.systemWatts == nil, "unplugged a minute ago: still waiting for a window that starts after it settled")
        tracker.ingest(reading(at: 180, joules: [1: 180], systemMilliwatts: 15_000))
        check(abs((tracker.snapshot.systemWatts ?? 0) - 15.0) < 0.1, "settled: the system figure is back (15 W)")

        //     The gauge lags a plug or unplug: right after one, its numbers aren't used. (A Mac using 13 W
        //     read 31 W moments after being unplugged.)
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0], systemMilliwatts: 15_000))
        tracker.ingest(reading(at: 60, joules: [1: 60], systemMilliwatts: 15_000))
        tracker.ingest(reading(at: 120, joules: [1: 120], onBattery: false, gaugeKnown: false))
        tracker.ingest(reading(at: 135, joules: [1: 135], charge: 9_000, loadNowWatts: 31.0))   // unplugged; the gauge still shows the charger's era
        check(abs((tracker.snapshot.systemWatts ?? 0) - 15.0) < 0.2, "unplugging: the gauge's first reading afterwards (31 W) isn't used")
        tracker.ingest(reading(at: 195, joules: [1: 195], charge: 9_000 - 31 * 60 * mAhPerJoule, loadNowWatts: 31.0))   // starts inside the settling time
        check(abs((tracker.snapshot.systemWatts ?? 15.0) - 15.0) < 0.2, "unplugging: nor the window that starts inside the settling time")
        tracker.ingest(reading(at: 255, joules: [1: 255], charge: 9_000 - (31 + 13) * 60 * mAhPerJoule, loadNowWatts: 13.0))   // starts at 195 (135 + 60): trusted again
        check((tracker.snapshot.systemWatts ?? 0) < 15.0, "unplugging: once settled, the new readings count again")

        // 13. The chip's own counters split the rest of the Mac's draw into measured parts.
        func chipAt(_ cpu: Double, _ gpu: Double, _ neural: Double, _ memory: Double) -> ChipEnergy {
            ChipEnergy(cpu: cpu, gpu: gpu, neural: neural, memory: memory)
        }
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0, 2: 0], chip: chipAt(1000, 500, 20, 300)))
        tracker.ingest(reading(at: 60, joules: [1: 180, 2: 30], chip: chipAt(1240, 530, 20, 360)))   // chip: CPU 4 W, GPU 0.5 W, memory 1 W
        snap = tracker.snapshot
        check(abs((snap.chip?.cpu ?? 0) - 4.0) < 0.01 && abs((snap.chip?.gpu ?? 0) - 0.5) < 0.01
              && abs((snap.chip?.memory ?? 0) - 1.0) < 0.01, "chip: watts are each counter's increase over the window")
        check(abs(snap.appScale - 4.0 / 3.5) < 0.001 && abs(snap.appsWatts - 4.0) < 0.01,
              "scaling: apps (3.5 W by macOS's estimate) are scaled up to the chip's 4 W processor total")
        check(abs((snap.apps.first?.watts ?? 0) - 3.0 * 4.0 / 3.5) < 0.01, "scaling: each app by the same factor (A 3.0 -> 3.43 W)")
        check(abs((snap.backgroundWatts ?? 0)) < 0.02, "chip: nothing left over once the apps match the processor total")
        check(abs((snap.graphicsAndMemoryWatts ?? 0) - 1.5) < 0.02, "chip: graphics and memory are 1.5 W")
        check(abs((snap.everythingElseWatts ?? 0) - 9.5) < 0.2, "chip: screen and the rest is 15 - 4 - 1.5 = 9.5 W")
        //     More app energy than the chip counted (the two clocks differ a little): background is 0, never negative.
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0], chip: chipAt(1000, 500, 20, 300)))
        tracker.ingest(reading(at: 60, joules: [1: 240], chip: chipAt(1180, 500, 20, 300)))           // apps 4 W, chip CPU 3 W
        check((tracker.snapshot.backgroundWatts ?? -1) == 0 && tracker.snapshot.appScale == 1,
              "chip: background never goes negative, and apps are never scaled down")
        check(abs((tracker.snapshot.everythingElseWatts ?? 0) - 11.0) < 0.2, "chip: the apps' 4 W are what's subtracted then")
        //     Scaling is capped: the leftover (system services) isn't all blamed on apps, and heavy uses the scaled figure.
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0, 2: 0], chip: chipAt(1000, 500, 20, 300)))
        tracker.ingest(reading(at: 200, joules: [1: 500, 2: 100], chip: chipAt(2200, 500, 20, 300)))   // chip CPU 6 W; apps 3 W (A 2.5, B 0.5)
        snap = tracker.snapshot
        check(abs(snap.appScale - AppPowerTracker.appScaleLimit) < 0.001, "scaling: capped at \(AppPowerTracker.appScaleLimit)x, not the 2x the chip would imply")
        check(abs((snap.apps.first?.watts ?? 0) - 3.75) < 0.01 && abs(snap.appsWatts - 4.5) < 0.01, "scaling: A 2.5 W -> 3.75 W, apps 4.5 W")
        check(abs((snap.backgroundWatts ?? 0) - 1.5) < 0.02, "scaling: the other 1.5 W stays 'other processor use'")
        check(snap.heavy?.name == "A", "scaling: heavy is judged on the scaled figure (3.75 W; 2.5 W alone wouldn't be)")
        //     Battery share per app scales too.
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0], chip: chipAt(1000, 500, 20, 300)))
        tracker.ingest(reading(at: 100, joules: [1: 100], chip: chipAt(1130, 500, 20, 300)))           // apps 1 W, chip 1.3 W
        check(abs((tracker.snapshot.apps.first?.usedWh ?? 0) - 100 * 1.3 / 3600) < 0.0005, "scaling: watt-hours used scale with it")
        //     Counters that go backwards or imply an absurd power are dropped, and the lump comes back.
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0, 2: 0], chip: chipAt(1000, 500, 20, 300)))
        tracker.ingest(reading(at: 60, joules: [1: 180, 2: 30], chip: chipAt(900, 530, 20, 360)))
        check(tracker.snapshot.chip == nil && abs((tracker.snapshot.everythingElseWatts ?? 0) - 11.5) < 0.2,
              "chip: a counter that went backwards is ignored; 'everything else' is system minus apps again")
        check(tracker.takeRejections().count == 1, "chip: and it's logged")
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0], chip: chipAt(1000, 500, 20, 300)))
        tracker.ingest(reading(at: 60, joules: [1: 60], chip: chipAt(1e15, 500, 20, 300)))
        check(tracker.snapshot.chip == nil, "chip: an impossible increase is ignored")
        //     Which IOReport channels count, and in what unit.
        check(ChipMeter.part(ofChannel: "CPU Energy") == .cpu && ChipMeter.part(ofChannel: "DIE_1_CPU Energy") == .cpu, "channels: CPU Energy (also per die)")
        check(ChipMeter.part(ofChannel: "GPU Energy") == .gpu, "channels: GPU Energy")
        check(ChipMeter.part(ofChannel: "ANE0") == .neural && ChipMeter.part(ofChannel: "DRAM0") == .memory
              && ChipMeter.part(ofChannel: "AMCC0") == .memory && ChipMeter.part(ofChannel: "DCS0") == .memory,
              "channels: neural engine and memory parts")
        check(ChipMeter.part(ofChannel: "PACC1_CPU") == nil && ChipMeter.part(ofChannel: "GPU0") == nil
              && ChipMeter.part(ofChannel: "PCIe Port 0 Energy") == nil && ChipMeter.part(ofChannel: "EACC_CPU0") == nil,
              "channels: per-core parts (already in the totals) and PCIe are not added again")
        check(ChipMeter.joules(perUnit: "mJ") == 1e-3 && ChipMeter.joules(perUnit: "nJ") == 1e-9
              && ChipMeter.joules(perUnit: "bananas") == nil, "channels: known units convert, unknown ones are skipped")

        // 14. A build: compiler processes start and end between readings, so they're never seen. Their time
        //     reaches their parent's children total; it becomes energy at the rate live processes burn.
        let cmake = AppGroup(id: "process:cmake", name: "cmake", path: nil)
        let ninja = AppGroup(id: "process:ninja", name: "ninja", path: nil)
        let clang = AppGroup(id: "process:clang", name: "clang", path: nil)
        let build: [pid_t: AppGroup] = [9: cmake, 10: ninja, 11: clang, 12: clang]
        tracker = AppPowerTracker()
        //     t=0: cmake(9) -> ninja(10) -> clang(11) running; ninja has already reaped 5 s of compiler time.
        tracker.ingest(reading(at: 0, joules: [9: 0, 10: 0, 11: 4], cpu: [9: 0.01, 10: 0.1, 11: 1.0],
                               children: [9: 0, 10: 5.0], parents: [10: 9, 11: 10], extraGroups: build))
        //     t=60: clang 11 finished (2 s in all), 30 s of compiler runs came and went, clang 12 is live
        //     (8 J in 2 s of processor: 4 J per processor-second).
        tracker.ingest(reading(at: 60, joules: [9: 0, 10: 0.2, 12: 8], cpu: [9: 0.01, 10: 0.15, 12: 2.0],
                               children: [9: 0, 10: 5.0 + 2.0 + 30], parents: [10: 9, 12: 10], extraGroups: build))
        snap = tracker.snapshot
        let ninjaWatts = snap.apps.first { $0.name == "ninja" }?.watts ?? 0
        //     New energy: clang 11's last second + 30 s of short runs = 31 s x 4 J/s = 124 J (+0.2 J own) over 60 s.
        check(abs(ninjaWatts - (124 + 0.2) / 60) < 0.02, "build: the compiler runs nobody saw count for the tool that ran them (2.07 W)")
        check((snap.apps.first { $0.name == "ninja" }?.startedShare ?? 0) > 0.95, "build: and it says that's mostly what it started")
        check(abs((snap.apps.first { $0.name == "clang" }?.watts ?? 0) - 8.0 / 60) < 0.01, "build: a compiler still running counts as itself")
        //     t=120: ninja (10) exits; cmake (9) now holds its whole total: 0.2 s own, the 37 s from before,
        //     clang 12's 2 s (seen live at t=60, so already counted) and 8 s of new runs.
        tracker.ingest(reading(at: 120, joules: [9: 0.01], cpu: [9: 0.012],
                               children: [9: 0.2 + 37 + 2 + 8], parents: [:], extraGroups: build))
        snap = tracker.snapshot
        let cmakeJoules = (snap.apps.first { $0.name == "cmake" }?.watts ?? 0) * 120
        //     Only what wasn't counted before: ninja's 0.05 s since t=60 and the 8 s of new runs = 8.05 s x 4 J/s.
        check(abs(cmakeJoules - (8.05 * 4 + 0.01)) < 0.05, "build: when the tool exits, its parent gets only what wasn't counted yet")
        check(tracker.takeRejections().isEmpty, "build: nothing in it looks like a glitch")
        //     Busy idle apps on the efficiency cores mustn't set the rate: the tool's own running
        //     processes do. Here an app burns 20 s of processor at 0.5 J/s; the build's live compiler 4 J/s.
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0, 10: 0], cpu: [1: 0, 10: 0.1],
                               children: [10: 0], parents: [10: 9], extraGroups: [10: ninja]))
        tracker.ingest(reading(at: 60, joules: [1: 10, 10: 0, 12: 4], cpu: [1: 20, 10: 0.1, 12: 1.0],
                               children: [10: 30], parents: [10: 9, 12: 10], extraGroups: [10: ninja, 12: clang]))
        check(abs((tracker.snapshot.apps.first { $0.name == "ninja" }?.watts ?? 0) - 30 * 4.0 / 60) < 0.05,
              "build: finished runs are priced like the tool's running ones (4 J/s), not like idle apps (2 W)")
        //     Next window with no compiler caught running: the tool's last rate is reused.
        tracker.ingest(reading(at: 120, joules: [1: 20, 10: 0], cpu: [1: 40, 10: 0.1],
                               children: [10: 46.0], parents: [10: 9], extraGroups: [10: ninja]))
        let ninjaTotal = (tracker.snapshot.apps.first { $0.name == "ninja" }?.watts ?? 0) * 120
        check(abs(ninjaTotal - (30 + 15) * 4.0) < 1, "build: with none running at the moment, its last rate is kept")
        //     With the chip's counters: what the build started is already priced at its own measured rate and
        //     isn't scaled again; what was read from running processes is. Chip CPU 6 W over 60 s (360 J):
        //     the build's finished runs 120 J, live processes 68 J (app A 60, the running compiler 8).
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0, 10: 0], chip: chipAt(1000, 500, 20, 300), cpu: [1: 0, 10: 0.1],
                               children: [10: 0], parents: [10: 9], extraGroups: [10: ninja]))
        tracker.ingest(reading(at: 60, joules: [1: 60, 10: 0, 12: 8], chip: chipAt(1360, 500, 20, 300),
                               cpu: [1: 30, 10: 0.1, 12: 2.0], children: [10: 30],
                               parents: [10: 9, 12: 10], extraGroups: [10: ninja, 12: clang]))
        snap = tracker.snapshot
        check(abs((snap.apps.first { $0.name == "ninja" }?.watts ?? 0) - 2.0) < 0.01,
              "build + chip: what the build started isn't scaled up (ninja 2.0 W, not 3.0)")
        check(abs((snap.apps.first { $0.name == "A" }?.watts ?? 0) - 1.5) < 0.01 && abs(snap.appScale - 1.5) < 0.001,
              "build + chip: running apps still are (A 1.0 -> 1.5 W)")
        check(abs(snap.appsWatts - 3.7) < 0.01 && abs((snap.backgroundWatts ?? 0) - 2.3) < 0.02,
              "build + chip: apps 3.7 W, the other 2.3 W stays 'other processor use'")
        check(abs((snap.apps.first { $0.name == "ninja" }?.usedWh ?? 0) - 120.0 / 3600) < 0.0005,
              "build + chip: and its battery use isn't scaled either")

        // 15. The window on show: "now" is the newest reading alone; longer ones reach further back. The
        //     alert and what phones are told stay on the steady 3 minutes whatever is shown.
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0]))
        for step in 1...60 {   // 10 minutes in 10 s readings: A at 1 W, then 12 W for the last 30 s
            let t = Double(step) * 10
            tracker.ingest(reading(at: t, joules: [1: t <= 570 ? t : 570 + (t - 570) * 12]))
        }
        func wattsOfA() -> Double { tracker.snapshot.apps.first { $0.name == "A" }?.watts ?? 0 }
        tracker.setDisplay(seconds: 0)
        check(abs(wattsOfA() - 12) < 0.01 && abs(tracker.snapshot.coveredSeconds - 10) < 0.01, "window: 'now' is the newest reading alone (12 W over 10 s)")
        tracker.setDisplay(seconds: 60)
        let oneMinute: Double = 390.0 / 60.0      // 30 s at 1 W, 30 s at 12 W
        check(abs(wattsOfA() - oneMinute) < 0.3, "window: one minute averages the burst with the calm before it (6.5 W)")
        tracker.setDisplay(seconds: 300)
        let fiveMinutes: Double = 630.0 / 300.0   // 270 s at 1 W, 30 s at 12 W
        check(abs(wattsOfA() - fiveMinutes) < 0.1, "window: five minutes (2.1 W)")
        tracker.setDisplay(seconds: 900)
        let tenMinutes: Double = 930.0 / 600.0    // 570 s at 1 W, 30 s at 12 W
        let tenCovered: Bool = abs(tracker.snapshot.coveredSeconds - 600) < 0.01
        check(abs(wattsOfA() - tenMinutes) < 0.05 && tenCovered,
              "window: fifteen minutes uses all there is so far (10 minutes, 1.55 W)")
        let steadyWatts: Double = tracker.steady.apps.first?.watts ?? 0
        let threeMinutes: Double = 510.0 / 180.0  // 150 s at 1 W, 30 s at 12 W
        check(abs(steadyWatts - threeMinutes) < 0.1, "window: the steady figure stays on 3 minutes (2.8 W)")
        tracker.setDisplay(seconds: 0)
        check(tracker.snapshot.heavy == nil, "window: a 30 s burst showing 12 W 'now' doesn't raise the alert (2.8 W over 3 minutes)")
        //     On a few seconds the charge counter's steps are too coarse: the instant readings are used.
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0], charge: 9_000, loadNowWatts: 20))
        tracker.ingest(reading(at: 10, joules: [1: 10], charge: 9_000, loadNowWatts: 22))   // the counter hasn't stepped yet
        check(abs((tracker.snapshot.systemWatts ?? 0) - 21) < 0.01, "window: over 10 s the whole-Mac figure is the instant readings (21 W), not a counter that hasn't stepped (0 W)")

        // 16. Graphics: the chip's graphics energy is shared out by how long each app kept it busy.
        tracker = AppPowerTracker()
        tracker.ingest(reading(at: 0, joules: [1: 0, 2: 0], gpu: [1: 0, 2: 0, 77: 0], chip: chipAt(1000, 500, 20, 300)))
        //     60 s: chip CPU 2 W (A 1 W, B 1 W), graphics 10 W; A busy 30 s, B 10 s, an unreadable process 10 s.
        tracker.ingest(reading(at: 60, joules: [1: 60, 2: 60], gpu: [1: 30, 2: 10, 77: 10], chip: chipAt(1120, 1100, 20, 360)))
        snap = tracker.snapshot
        let gameA = snap.apps.first { $0.name == "A" }
        check(abs((gameA?.gpuWatts ?? 0) - 6) < 0.01 && abs((gameA?.watts ?? 0) - 7) < 0.01, "graphics: A kept the chip busy 3/5 of the time: 6 of its 10 W, 7 W in all")
        check(abs(snap.appsGraphicsWatts - 8) < 0.01 && abs((snap.graphicsAndMemoryWatts ?? 0) - 3) < 0.01,
              "graphics: the 2 W no app accounts for and memory's 1 W stay in 'Graphics & memory'")
        check(abs((snap.everythingElseWatts ?? 0) - (15 - 2 - 11)) < 0.2, "graphics: nothing is counted twice (screen and the rest 2 W)")
        check(snap.heavy?.name == "A", "graphics: an app that is heavy only through graphics is called out")
        check(abs((gameA?.usedWh ?? 0) - (60 + 360) / 3600.0) < 0.001, "graphics: and it counts toward its battery use")

        // 17. Fans: the speed for each mode, inside each fan's own limits, and the helper's strict arguments.
        let fan = FanInfo(index: 0, rpm: 2000, minimum: 1350, maximum: 5349, target: 2000, forced: false)
        check(FanRules.target(for: .auto, fan: fan, temperature: 60) == nil, "fans: automatic sets nothing")
        check(FanRules.target(for: .fullBlast, fan: fan, temperature: nil) == 5349, "fans: full blast is the fan's own top speed")
        check(FanRules.target(for: .constant(rpm: 3000), fan: fan, temperature: nil) == 3000
              && FanRules.target(for: .constant(rpm: 500), fan: fan, temperature: nil) == 1350
              && FanRules.target(for: .constant(rpm: 9000), fan: fan, temperature: nil) == 5349, "fans: a constant speed is kept inside the fan's limits")
        let curve = FanMode.sensor(.processor, start: 50, full: 90)
        check(FanRules.target(for: curve, fan: fan, temperature: 40) == 1350 && FanRules.target(for: curve, fan: fan, temperature: 95) == 5349,
              "fans: sensor mode is slowest below the start and fastest above the top")
        check(abs((FanRules.target(for: curve, fan: fan, temperature: 70) ?? 0) - (1350 + 3999 * 0.5)) < 0.01, "fans: and a straight line between (70° of 50-90° is halfway)")
        check(FanRules.target(for: curve, fan: fan, temperature: nil) == nil, "fans: no reading means no guess (the helper then gives the fans back)")
        check(FanRules.guarded(2000, fan: fan, floor: 0) == 2000 && FanRules.guarded(2000, fan: fan, floor: 1) == 5349
              && abs(FanRules.guarded(2000, fan: fan, floor: 0.6) - (1350 + 3999 * 0.6)) < 0.01 && FanRules.guarded(5000, fan: fan, floor: 0.6) == 5000,
              "heat guard: the fans never run below its floor, and it never slows a faster setting")
        let idling = FanInfo(index: 0, rpm: 1350, minimum: 1350, maximum: 5349, target: 1350, forced: true)
        let pushed = FanInfo(index: 0, rpm: 2100, minimum: 1350, maximum: 5349, target: 2150, forced: true)
        let macOSBusy = FanInfo(index: 0, rpm: 4300, minimum: 1350, maximum: 5349, target: 4300, forced: false)
        check(!FanRules.working(idling) && FanRules.working(pushed) && !FanRules.working(macOSBusy),
              "fan button: lit only for a fan Batron holds above its slowest, not one idling or one macOS is running")
        var heat = HeatGuard()
        var guardFloor = 0.0
        for second in 0..<60 { guardFloor = heat.update(processor: 80, now: Double(second)) }
        check(guardFloor == 0, "heat guard: at 80° it has no say")
        for second in 60..<180 { guardFloor = heat.update(processor: 101, now: Double(second)) }
        check(guardFloor == 0.6, "heat guard: a steady 101° brings the fans to 3 of 5 steps, without letting go of them")
        for second in 180..<300 { guardFloor = heat.update(processor: 106, now: Double(second)) }
        check(guardFloor == 1, "heat guard: 105° and over is flat out")
        for second in 300..<310 { guardFloor = heat.update(processor: 85, now: Double(second)) }
        check(guardFloor == 0.8, "heat guard: cooling, it comes down one step at a time, not all at once")
        for second in 310..<400 { guardFloor = heat.update(processor: 85, now: Double(second)) }
        check(guardFloor == 0, "heat guard: once the chip is clearly cool the fans are quiet again within 100 seconds")
        // A load where the lower step can't hold: every step down to 1 heats the chip straight back up.
        var bouncing = HeatGuard()
        var clock = 0.0, ups = 0, before = 0
        for _ in 0..<1800 {
            clock += 1
            before = bouncing.level
            _ = bouncing.update(processor: bouncing.level >= 2 ? 94.5 : 103, now: clock)
            if bouncing.level > before { ups += 1 }
        }
        // After each bounce the next try waits 90 s, then 3, 6 and 10 minutes.
        check(ups <= 6 && bouncing.downDwell == 600, "heat guard: when a step down doesn't hold, it waits longer before trying again (\(ups) climbs in 30 minutes)")
        var sudden = HeatGuard()
        _ = sudden.update(processor: 70, now: 0)
        check(sudden.update(processor: 109, now: 1) == 1, "heat guard: one reading of 108° or more is flat out at once")
        var spiky = HeatGuard()
        check(spiky.update(processor: 98.9, now: 0) == 0.2, "heat guard: a first reading isn't rounded up (98.9° starts on step 1, not 2)")
        var carried = HeatGuard(startingLevel: 3)
        check(carried.update(processor: 97, now: 0) == 0.6, "heat guard: a new one carries on from the step the last one was on")
        guardSimulation()
        check(!FanRules.worthChanging(from: 3000, to: 3040, fan: fan) && FanRules.worthChanging(from: 3000, to: 3200, fan: fan), "fans: small wobbles aren't sent to the fans")
        check(FanMode(arguments: ["constant", "3000"]) == .constant(rpm: 3000) && FanMode(arguments: ["max"]) == .fullBlast
              && FanMode(arguments: ["sensor", "graphics", "45", "80"]) == .sensor(.graphics, start: 45, full: 80), "fans: the helper reads the modes back")
        check(FanMode(arguments: ["sensor", "processor", "80", "60"]) == nil && FanMode(arguments: ["sensor", "processor", "20", "200"]) == nil
              && FanMode(arguments: ["constant", "nan"]) == nil && FanMode(arguments: ["constant", "3000", "x"]) == nil
              && FanMode(arguments: ["sensor", "lid", "50", "85"]) == nil && FanMode(arguments: []) == nil, "fans: and refuses anything that doesn't make sense")
        for mode in [FanMode.constant(rpm: 2500), .fullBlast, .sensor(.battery, start: 35, full: 45), .auto] {
            check(FanMode(arguments: mode.arguments) == mode, "fans: \(mode.arguments.joined(separator: " ")) survives the trip to the helper")
        }

        // 18. Sensor mode holds a few fixed speeds instead of following every flicker.
        check(FanMode(arguments: ["sensor", "case", "38", "48"]) == .sensor(.enclosure, start: 38, full: 48), "steady: the case sensor is a choice")
        // A processor that swings 43-61° every second (measured at idle) on a 40-70° range.
        var steady = SteadyCurve(start: 40, full: 70)
        var seen: [Int] = []
        for second in 0..<300 {
            let level = steady.step(temperature: second % 2 == 0 ? 43 : 61, now: Double(second))
            if second >= 40, seen.last != level { seen.append(level) }
        }
        check(seen.count == 1, "steady: a temperature bouncing 18° every second leaves the fans at one speed (\(seen))")
        check(abs((steady.average ?? 0) - 52) < 1.5, "steady: because it goes by the average (52°)")
        // Getting hot: a case warming from 38° to 48° over five minutes.
        steady = SteadyCurve(start: 38, full: 48)
        var levels: [Int] = [], times: [Double] = []
        for second in 0..<400 {
            let level = steady.step(temperature: min(48, 38 + Double(second) / 30), now: Double(second))
            if levels.last != level { levels.append(level); times.append(Double(second)) }
        }
        check(levels == [0, 1, 2, 3, 4, 5], "steady: warming up goes through the steps one at a time, up to full speed (\(levels))")
        // A sudden jump (a build starts) isn't made to wait.
        steady = SteadyCurve(start: 38, full: 48)
        _ = steady.step(temperature: 38, now: 0)
        var reached = 0.0
        for second in 1..<100 { _ = steady.step(temperature: 38, now: Double(second)) }
        for second in 1..<120 where steady.step(temperature: 48, now: 99 + Double(second)) >= 4 && reached == 0 { reached = Double(second) }
        check(reached >= 5 && reached <= 30, "steady: a real jump in heat gets to the upper speeds within half a minute (\(reached) s)")
        // Cooling: down again, but never two changes less than 45 s apart.
        levels = []; times = []
        for second in 0..<600 {
            let level = steady.step(temperature: 38, now: 219 + Double(second))
            if levels.last != level { levels.append(level); times.append(Double(second)) }
        }
        let gaps = zip(times.dropFirst(), times.dropFirst(2)).map { $1 - $0 }
        check(levels.first == 5 && levels.last == 0 && gaps.allSatisfy { $0 >= 45 }, "steady: cooling down steps back to the slowest, at least 45 s between changes (\(levels), \(gaps))")
        check(steady.temperature(forStep: 0) == 38 && steady.temperature(forStep: 5) == 48, "steady: the steps span the whole range")

        // 19. Following power instead of a temperature: the same steady steps, in watts.
        check(FanMode(arguments: ["sensor", "power", "10", "55"]) == .sensor(.power, start: 10, full: 55)
              && FanMode(arguments: ["sensor", "power", "2", "300"]) == nil
              && FanMode(arguments: ["sensor", "case", "10", "55"]) == nil, "power: watts have their own range, and a case can't be given one in watts")
        // A build that comes and goes: 60 W for 5 s out of every 20, 20 W otherwise (30 W on average).
        steady = SteadyCurve(start: 10, full: 55, averagingSeconds: FanSensor.power.averagingSeconds)
        seen = []
        for second in 0..<600 {
            let level = steady.step(temperature: second % 20 < 5 ? 60 : 20, now: Double(second))
            if second >= 200, seen.last != level { seen.append(level) }
        }
        check(seen == [2], "power: bursts of 60 W in a 30 W average leave the fans at one middle speed (\(seen))")
        // Sustained heavy work: 20 W, then 55 W and it stays there.
        steady = SteadyCurve(start: 10, full: 55, averagingSeconds: FanSensor.power.averagingSeconds)
        for second in 0..<120 { _ = steady.step(temperature: 20, now: Double(second)) }
        reached = 0
        var top = 0
        for second in 0..<240 {
            top = steady.step(temperature: 55, now: 120 + Double(second))
            if top >= 3, reached == 0 { reached = Double(second) }
        }
        check(reached >= 10 && reached <= 45 && top == 5, "power: sustained heavy work has the fans well up within 45 s (\(reached) s) and at full in the end")

        // 20. The keyboard light button: off → lowest → brightest → off, and levels set elsewhere.
        check(KeyboardLight.Level.off.next == .low && KeyboardLight.Level.low.next == .high && KeyboardLight.Level.high.next == .off,
              "keyboard: one click at a time goes off, lowest, brightest, off")
        check(KeyboardLight.Level.other.next == .off, "keyboard: a level set with the keys goes to off on the next click")
        check(KeyboardLight.Level.low.brightness == 1.0 / 16 && KeyboardLight.Level.high.brightness == 1 && KeyboardLight.Level.off.brightness == 0,
              "keyboard: lowest is one key step (1/16), brightest is full")
        check(KeyboardLight.level(for: 0) == .off && KeyboardLight.level(for: 0.0625) == .low && KeyboardLight.level(for: 1) == .high
              && KeyboardLight.level(for: 0.5) == .other && KeyboardLight.level(for: 0.125) == .other, "keyboard: what macOS reports is read back as the right level")

        energyChecks()
        check(DeviceBattery.isFull(charging: true, percent: 100, watts: nil) && DeviceBattery.isFull(charging: true, percent: 100, watts: 0.2),
              "phones: 100% on the charger with nothing going in is full, not charging")
        check(!DeviceBattery.isFull(charging: true, percent: 100, watts: 4) && !DeviceBattery.isFull(charging: true, percent: 99, watts: 0)
              && !DeviceBattery.isFull(charging: false, percent: 100, watts: nil),
              "phones: still topping up at 100%, at 99%, or off the charger is not 'full'")
        let constant = FanButton.readout(choice: .constant, rpm: 2120, sensor: .enclosure, reading: 50)
        check(constant == FanButton.Readout(symbol: "fan.fill", value: "2100", unit: "rpm"), "fan button: a constant speed is a fan, the speed and 'rpm'")
        let hot = FanButton.readout(choice: .sensor, rpm: 2100, sensor: .processor, reading: 103.6)
        check(hot == FanButton.Readout(symbol: "thermometer.medium", value: "104°"), "fan button: following a sensor is a thermometer and degrees, three digits too")
        let watts = FanButton.readout(choice: .sensor, rpm: 2100, sensor: .power, reading: 52.8)
        check(watts == FanButton.Readout(symbol: "bolt.fill", value: "53", unit: "W"), "fan button: following the power is a bolt and watts")
        let unread = FanButton.readout(choice: .sensor, rpm: 2100, sensor: .battery, reading: nil)
        check(unread?.value == "–°" && FanButton.readout(choice: .auto, rpm: 2100, sensor: .battery, reading: 30) == nil,
              "fan button: no reading yet is a dash, automatic shows no number")
        check(FanButton.readout(choice: .fullBlast, rpm: 2100, sensor: .power, reading: 50)?.value == "Max", "fan button: full blast says Max")

        if live { runLive() }
        print(failures == 0 ? "\nall passed" : "\n\(failures) FAILED")
        return failures == 0 ? 0 : 1
    }

    /// The heat guard against a chip like the one measured (a 16-inch MacBook Pro): every fan step
    /// is worth about 3 degrees at 68 W, the hottest core follows with a 12 second lag and wobbles.
    private static func guardSimulation() {
        func run(_ guardian: inout HeatGuard, temperature: inout Double, watts: Double, from: Int, seconds: Int) -> (changes: Int, hottest: Double) {
            var changes = 0, hottest = 0.0
            for second in from..<(from + seconds) {
                let settles: Double = 45 + watts * (0.93 - 0.046 * Double(guardian.level))
                temperature += (settles - temperature) * (1 - exp(-1.0 / 12))
                let reading: Double = temperature + 1.5 * sin(Double(second) * 1.7)
                let level = guardian.level
                _ = guardian.update(processor: reading, now: Double(second))
                if guardian.level != level && second - from >= 120 { changes += 1 }
                if second - from >= 120 { hottest = max(hottest, temperature) }
            }
            return (changes, hottest)
        }
        var guardian = HeatGuard()
        var temperature = 60.0
        let heavy = run(&guardian, temperature: &temperature, watts: 68, from: 0, seconds: 1800)
        check(heavy.changes <= 2 && heavy.hottest < 103 && guardian.level >= 2,
              "heat guard: half an hour at 68 W settles on one fan step (\(heavy.changes) changes after the first 2 minutes, step \(guardian.level), hottest \(Int(heavy.hottest))°)")
        var quietAfter = -1
        for second in 0..<300 where quietAfter < 0 {
            _ = run(&guardian, temperature: &temperature, watts: 15, from: 1800 + second, seconds: 1)
            if guardian.level == 0 { quietAfter = second }
        }
        check(quietAfter >= 0 && quietAfter <= 120, "heat guard: when the work ends the fans are back to the quiet setting in \(quietAfter) s")
        let light = run(&guardian, temperature: &temperature, watts: 40, from: 2400, seconds: 900)
        check(guardian.level == 0 && light.changes == 0, "heat guard: a moderate 40 W never wakes it (hottest \(Int(light.hottest))°)")
        let burst = run(&guardian, temperature: &temperature, watts: 85, from: 3300, seconds: 600)
        check(guardian.level >= 4 && burst.hottest < 108, "heat guard: at 85 W it goes to step \(guardian.level) and holds \(Int(burst.hottest))°")
    }

    /// The energy log: adding up, sleep not billed, a new start-up starting over, the rolling windows.
    private static func energyChecks() {
        let boot = t0.addingTimeInterval(-3600)
        var log = EnergyLog()
        for i in 0...240 { log.add(watts: 12, now: t0.addingTimeInterval(Double(i) * 15), boot: boot, interval: 15) }
        // 240 steps of 15 s at 12 W = 1 h = 12 Wh, plus the first reading's own 15 s.
        check(abs(log.bootWh - 12.05) < 0.01, "energy: 12 W for an hour is 12 Wh")
        check(abs(log.summary(now: t0.addingTimeInterval(3600), boot: boot).dayWh - log.bootWh) < 1e-9, "energy: the last 24 h holds all of it")
        let before = log.bootWh
        log.add(watts: 12, now: t0.addingTimeInterval(3600 + 8 * 3600), boot: boot, interval: 15)   // after 8 h asleep
        check(abs(log.bootWh - before - 12 * 15 / 3600.0) < 1e-9, "energy: a night asleep counts as one reading, not 8 hours")
        log.add(watts: 999, now: t0.addingTimeInterval(9 * 3600 + 15), boot: boot, interval: 15)
        check(log.bootPeakW == 12, "energy: an impossible reading is thrown away")
        let later = t0.addingTimeInterval(2 * 86400)
        log.add(watts: 10, now: later, boot: later.addingTimeInterval(-60), interval: 15)
        let summary = log.summary(now: later, boot: later.addingTimeInterval(-60))
        check(abs(summary.bootWh - 10 * 15 / 3600.0) < 1e-9, "energy: a new start-up starts its own count")
        check(summary.dayWh < 0.05 && summary.weekWh > 12, "energy: two days on, the last 24 h drops the old hours and the week keeps them")
        let weekOn = t0.addingTimeInterval(8 * 86400)
        log.add(watts: 10, now: weekOn, boot: later.addingTimeInterval(-60), interval: 15)
        check(log.slots.allSatisfy { $0.t >= Int64(weekOn.timeIntervalSince1970) - EnergyLog.keptSeconds }, "energy: slots older than a week are dropped")
        var hourly = EnergyLog()
        for i in 0...720 { hourly.add(watts: 20, now: t0.addingTimeInterval(Double(i) * 15), boot: boot, interval: 15) }   // 3 h at 20 W
        let lastHour = hourly.summary(now: t0.addingTimeInterval(3 * 3600), boot: boot)
        check(abs(lastHour.hourWh - 20) < 0.2 && abs(lastHour.hourSeconds - 3600) < 30, "energy: the last hour of a steady 20 W is 20 Wh")
        check(abs(hourly.summary(now: t0.addingTimeInterval(3 * 3600 + 1800), boot: boot).hourWh - 10) < 0.2,
              "energy: half an hour after it stopped, the last hour holds half")
        let spark = log.summary(now: t0.addingTimeInterval(3600), boot: boot).spark
        check(spark.count == 144, "energy: the graph has 144 ten-minute points")
        check(AppPowerTracker.chargingMacWatts(onBattery: false, batteryMillivolts: 12_000, batteryMilliamps: 2_000, adapterMilliwatts: 40_000) == 16,
              "energy: charging, the Mac's draw is the charger's 40 W less the battery's 24 W")
        check(AppPowerTracker.chargingMacWatts(onBattery: true, batteryMillivolts: 12_000, batteryMilliamps: -1_000, adapterMilliwatts: 0) == nil,
              "energy: on battery the charger estimate isn't used")
        let data = try? JSONEncoder().encode(log)
        let back = data.flatMap { try? JSONDecoder().decode(EnergyLog.self, from: $0) }
        check(back?.bootWh == log.bootWh && back?.slots == log.slots, "energy: the log survives saving and loading")
        check(EnergySummary.energyText(1234) == "1.23 kWh" && EnergySummary.energyText(312.4) == "312 Wh" && EnergySummary.energyText(4.567) == "4.57 Wh",
              "energy: Wh and kWh read naturally")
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
        if let chip = snap.chip {
            print(String(format: "chip: processor %.2f W, graphics %.2f W, neural %.2f W, memory %.2f W", chip.cpu, chip.gpu, chip.neural, chip.memory))
            print(String(format: "  -> macOS & services %.2f W, graphics & memory %.2f W, screen & everything else %@",
                         snap.backgroundWatts ?? 0, snap.graphicsAndMemoryWatts ?? 0,
                         snap.everythingElseWatts.map { String(format: "%.1f W", $0) } ?? "(none)"))
        } else {
            print("chip counters: not available")
        }
        if let heavy = snap.heavy { print("HEAVY: \(heavy.name) \(String(format: "%.1f W", heavy.watts))") }
        if let wh = snap.batteryWh { print(String(format: "battery holds %.1f Wh", wh)) }
    }
}
