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
                                accumulator: UInt64? = nil, loadNowWatts: Double? = nil,
                                gaugeKnown: Bool = true, chip: ChipEnergy? = nil) -> PowerReading {
        let samples = Int(seconds / 15)   // the gauge ticks about every 15 s
        var groups: [pid_t: AppGroup] = [1: appA, 2: appB, 3: me]
        quit.forEach { groups[$0] = nil }   // a process that's no longer running
        return PowerReading(
            time: t0.addingTimeInterval(seconds),
            energyNJ: joules.filter { !quit.contains($0.key) }.mapValues { UInt64(min($0 * 1e9, 1.8e19)) },
            gpuNS: gpu.mapValues { UInt64(min($0 * 1e9, 1.8e19)) },
            gpuUtilization: gpuUtilization,
            loadAccumulator: gaugeKnown ? (accumulator ?? UInt64(systemMilliwatts * Double(samples))) : nil,
            loadCount: gaugeKnown ? UInt64(samples) : nil,
            loadNowWatts: gaugeKnown ? (loadNowWatts ?? systemMilliwatts / 1000) : nil,
            onBattery: onBattery,
            batteryWh: 80,
            groups: groups,
            chip: chip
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

        // 12. Plugged in, the gauge's "load" counts the power going into the battery too: a Mac using about
        //     15 W while charging at 38 W read 80 W on a 73 W adapter. No figure beats a wrong one.
        check(AppPowerTracker.wholeMacWatts(onBattery: true, loadMilliwatts: 18_082, adapterMilliwatts: 0,
                                            batteryMilliamps: -1491) == 18.082, "on battery: the gauge's load is the Mac's draw")
        check(AppPowerTracker.wholeMacWatts(onBattery: false, loadMilliwatts: 80_657, adapterMilliwatts: 53_753,
                                            batteryMilliamps: 3035) == nil, "plugged in and charging: no whole-Mac figure")
        check(AppPowerTracker.wholeMacWatts(onBattery: false, loadMilliwatts: 12_300, adapterMilliwatts: 12_400,
                                            batteryMilliamps: 20) == 12.4, "plugged in, battery idle: the adapter's output is the draw")
        check(AppPowerTracker.wholeMacWatts(onBattery: false, loadMilliwatts: 12_300, adapterMilliwatts: 12_400,
                                            batteryMilliamps: nil) == nil, "plugged in, battery current unknown: no figure")
        check(AppPowerTracker.wholeMacWatts(onBattery: false, loadMilliwatts: 1, adapterMilliwatts: 9_000_000,
                                            batteryMilliamps: 0) == nil, "plugged in: an impossible adapter figure is dropped")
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
        tracker.ingest(reading(at: 135, joules: [1: 135], loadNowWatts: 31.0))        // unplugged; the gauge still shows the charger's era
        check(abs((tracker.snapshot.systemWatts ?? 0) - 15.0) < 0.2, "unplugging: the gauge's first reading afterwards (31 W) isn't used")
        tracker.ingest(reading(at: 195, joules: [1: 195], loadNowWatts: 31.0))        // window starts at 135, inside the settling time
        check(abs((tracker.snapshot.systemWatts ?? 0) - 15.0) < 0.2, "unplugging: nor the window that starts inside the settling time")
        tracker.ingest(reading(at: 255, joules: [1: 255], accumulator: 247_000, loadNowWatts: 13.0))   // starts at 195 (135 + 60): trusted again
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
