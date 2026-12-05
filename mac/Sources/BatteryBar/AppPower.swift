import Combine
import Darwin
import Foundation
import IOKit
import IOKit.ps

// MARK: - What is measured

/// One app (all its helper processes added together).
struct AppEntry: Identifiable, Equatable {
    let id: String
    var name: String
    /// The .app bundle on disk (for its icon); nil for plain background processes.
    var path: String?
    /// Processor energy macOS attributes to it, averaged over the recent window (scaled up to the
    /// chip's own total where that is known: see `AppPowerTracker.appScaleLimit`).
    var watts: Double
    /// Share of the graphics chip's time it used in that window (0...1).
    var gpuBusy: Double
    /// Energy used since the Mac was unplugged (or since Batty started), in watt-hours.
    var usedWh: Double
}

/// An app worth interrupting the user about.
struct HeavyApp: Equatable {
    let id: String
    let name: String
    let path: String?
    let watts: Double
    /// Graphics-chip busy share (0...1) when the GPU is what it's hammering.
    let gpuBusy: Double?
    /// Its share of the Mac's total drain (0...1), when on battery and known.
    let drainShare: Double?
    let onBattery: Bool

    var hitsGPU: Bool { (gpuBusy ?? 0) >= 0.35 }
}

struct AppPowerSnapshot: Equatable {
    /// Busiest first.
    var apps: [AppEntry] = []
    var appsWatts: Double = 0
    /// The whole Mac's average draw over the same window (from the battery gauge).
    var systemWatts: Double?
    var gpuUtilization: Int?
    var onBattery = false
    var since: Date?
    /// What a full battery holds, in watt-hours (for "% of the battery").
    var batteryWh: Double?
    var heavy: HeavyApp?
    /// False where macOS gives no per-app energy (Intel Macs).
    var available = false
    /// What the chip's own counters say each part used over the same window (nil where unavailable).
    var chip: ChipWatts?
    /// How much the apps' figures were scaled up to match the chip's processor total (1 = not).
    var appScale = 1.0

    /// Processor energy that belongs to no listed app: macOS itself, system services and the
    /// processes macOS doesn't let Batty look at. Only known with the chip's counters.
    var backgroundWatts: Double? {
        guard let chip, chip.cpu.isFinite, appsWatts.isFinite else { return nil }
        return max(0, chip.cpu - appsWatts)
    }

    /// Graphics, neural engine and memory, from the chip's counters.
    var graphicsAndMemoryWatts: Double? { chip?.graphicsAndMemory }

    /// What's left of the whole Mac's draw once the apps, and (when the chip's counters are
    /// available) the processor, graphics and memory are taken out: the screen, storage, ports,
    /// radios and power conversion.
    var everythingElseWatts: Double? {
        guard let systemWatts, systemWatts.isFinite, appsWatts.isFinite else { return nil }
        let measured = chip.map { max($0.cpu, appsWatts) + $0.graphicsAndMemory } ?? appsWatts
        guard systemWatts > measured else { return nil }
        let rest = systemWatts - measured
        return rest <= AppPowerTracker.maxPlausibleWatts ? rest : nil
    }
}

// MARK: - Reading the system

/// One look at the whole Mac. Cheap: a few milliseconds.
struct PowerReading {
    var time: Date
    var energyNJ: [pid_t: UInt64]
    var gpuNS: [pid_t: UInt64]
    var gpuUtilization: Int?
    var loadAccumulator: UInt64?
    var loadCount: UInt64?
    var loadNowWatts: Double?
    var onBattery: Bool
    var batteryWh: Double?
    /// Newly seen processes only: which app each belongs to.
    var groups: [pid_t: AppGroup]
    /// The chip's own energy counters (nil where unavailable).
    var chip: ChipEnergy? = nil
}

struct AppGroup: Equatable {
    let id: String
    let name: String
    let path: String?
}

enum PowerScanner {
    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var groupCache: [pid_t: AppGroup] = [:]

    static func read(now: Date = Date()) -> PowerReading {
        var energy: [pid_t: UInt64] = [:]
        var groups: [pid_t: AppGroup] = [:]

        let capacity = Int(proc_listallpids(nil, 0))
        var pids = [pid_t](repeating: 0, count: capacity + 64)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))

        cacheLock.lock()
        let known = groupCache
        cacheLock.unlock()
        var alive: [pid_t: AppGroup] = [:]

        for pid in pids.prefix(count) where pid > 0 {
            guard let nanojoules = energyNJ(pid) else { continue }
            energy[pid] = nanojoules
            if let cached = known[pid] {
                alive[pid] = cached
            } else if let group = group(of: pid) {
                alive[pid] = group
                groups[pid] = group
            }
        }
        cacheLock.lock()
        groupCache = alive
        cacheLock.unlock()

        let gpu = gpuUsage()
        let onBattery = isOnBattery()
        let load = systemLoad(onBattery: onBattery)
        return PowerReading(
            time: now, energyNJ: energy, gpuNS: gpu.perPid, gpuUtilization: gpu.utilization,
            loadAccumulator: load.accumulator, loadCount: load.count, loadNowWatts: load.watts,
            onBattery: onBattery, batteryWh: batteryCapacityWh(),
            groups: alive, chip: ChipMeter.read()
        )
    }

    // MARK: Processes

    private static func energyNJ(_ pid: pid_t) -> UInt64? {
        var info = rusage_info_v6()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V6, $0)
            }
        }
        return result == 0 ? info.ri_energy_nj : nil
    }

    /// The app a process belongs to: the outermost ".app" in its path, else its own name.
    static func group(of pid: pid_t) -> AppGroup? {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let path = String(cString: buffer)
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        if let index = parts.firstIndex(where: { $0.hasSuffix(".app") }) {
            let bundle = "/" + parts[...index].joined(separator: "/")
            let name = String(parts[index].dropLast(4))
            return AppGroup(id: bundle, name: name, path: bundle)
        }
        let name = parts.last.map(String.init) ?? "process \(pid)"
        return AppGroup(id: "process:\(name)", name: name, path: nil)
    }

    // MARK: Graphics

    /// Cumulative graphics time per process, and how busy the GPU is right now (0...100).
    private static func gpuUsage() -> (perPid: [pid_t: UInt64], utilization: Int?) {
        var perPid: [pid_t: UInt64] = [:]
        var utilization: Int?
        var accelerators: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &accelerators) == KERN_SUCCESS else {
            return ([:], nil)
        }
        defer { IOObjectRelease(accelerators) }

        func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }

        while case let accelerator = IOIteratorNext(accelerators), accelerator != 0 {
            defer { IOObjectRelease(accelerator) }
            if let stats = property(accelerator, "PerformanceStatistics") as? [String: Any],
               let busy = (stats["Device Utilization %"] as? NSNumber)?.intValue {
                utilization = max(utilization ?? 0, busy)
            }

            var children: io_iterator_t = 0
            guard IORegistryEntryCreateIterator(accelerator, kIOServicePlane,
                                                IOOptionBits(kIORegistryIterateRecursively), &children) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(children) }
            while case let child = IOIteratorNext(children), child != 0 {
                defer { IOObjectRelease(child) }
                guard let creator = property(child, "IOUserClientCreator") as? String,
                      let pid = pid(fromCreator: creator),
                      let usage = property(child, "AppUsage") as? [[String: Any]] else { continue }
                let time = usage.reduce(UInt64(0)) { $0 + ((($1["accumulatedGPUTime"]) as? NSNumber)?.uint64Value ?? 0) }
                perPid[pid, default: 0] += time
            }
        }
        return (perPid, utilization)
    }

    /// "pid 407, WindowServer" → 407.
    static func pid(fromCreator text: String) -> pid_t? {
        guard text.hasPrefix("pid ") else { return nil }
        let digits = text.dropFirst(4).prefix(while: { $0.isNumber })
        return pid_t(digits)
    }

    // MARK: Battery

    private static func smartBattery() -> io_service_t {
        IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    }

    /// The whole Mac's consumption: battery-gauge accumulators (exact averages over any window)
    /// plus the latest instant reading. Only trustworthy on battery: see `wholeMacWatts`.
    private static func systemLoad(onBattery: Bool) -> (accumulator: UInt64?, count: UInt64?, watts: Double?) {
        let service = smartBattery()
        guard service != 0 else { return (nil, nil, nil) }
        defer { IOObjectRelease(service) }
        guard let telemetry = IORegistryEntryCreateCFProperty(service, "PowerTelemetryData" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any] else { return (nil, nil, nil) }
        // These are signed integers (32-bit load and count, 64-bit accumulator). Read as unsigned, a
        // momentary -1 would become 1.8 x 10^19: that is how "everything else" once showed a quadrillion watts.
        func signed(_ key: String) -> Int64? { (telemetry[key] as? NSNumber)?.int64Value }
        func counter(_ key: String) -> UInt64? { signed(key).flatMap { $0 >= 0 ? UInt64($0) : nil } }
        let amperage = (IORegistryEntryCreateCFProperty(service, "Amperage" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSNumber)?.int64Value
        let watts = AppPowerTracker.wholeMacWatts(onBattery: onBattery, loadMilliwatts: signed("SystemLoad"),
                                                  adapterMilliwatts: signed("SystemPowerIn"), batteryMilliamps: amperage)
        // The accumulators average the same figure, so they carry the same flaw off battery.
        guard onBattery else { return (nil, nil, watts) }
        return (counter("AccumulatedSystemLoad"), counter("SystemLoadAccumulatorCount"), watts)
    }

    static func batteryCapacityWh() -> Double? {
        let service = smartBattery()
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        func number(_ key: String) -> Double? {
            (IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber)?.doubleValue
        }
        guard let milliampHours = number("AppleRawMaxCapacity") ?? number("NominalChargeCapacity"),
              let millivolts = number("Voltage"), milliampHours > 100, millivolts > 5000 else { return nil }
        return milliampHours * millivolts / 1_000_000
    }

    private static func isOnBattery() -> Bool {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() as String? else { return false }
        return source == kIOPSBatteryPowerValue
    }
}

// MARK: - Turning readings into answers

/// Keeps the last few minutes of readings and answers "who is using the power".
/// Plain value logic with no system calls, so it can be tested with made-up readings.
struct AppPowerTracker {
    /// How far back the averages look. A single burst doesn't make an app "heavy".
    static let windowSeconds: Double = 180
    /// An app becomes heavy at this many watts, and stays heavy until it falls under the lower mark.
    static let heavyEnterWatts = 3.0
    static let heavyExitWatts = 2.0
    /// Graphics: the chip must be this busy, with one app taking most of it.
    static let heavyGPUEnter = 0.50
    static let heavyGPUExit = 0.35
    /// macOS's per-app energy estimates run low against the chip's own processor counter: measured
    /// 60-71% under load and 49-68% idle (the rest is shared cluster power, kernel work and processes
    /// Batty can't read). With the chip's counter available the apps are scaled up to match it, but
    /// never down, and by at most this much: the idle shortfall is mostly system services that
    /// shouldn't be blamed on apps (so a share stays in "Other processor use"), and under load 1.4
    /// brought four busy processes to within 1% of the chip's increase.
    static let appScaleLimit = 1.5
    /// Not worth listing below this.
    static let listFloorWatts = 0.05
    /// No Mac draws more than this (the biggest adapters are 140-300 W), so a figure above it is a
    /// glitch in a counter, not a measurement, and is thrown away rather than averaged in.
    static let maxPlausibleWatts = 400.0

    /// The gauge's instantaneous load in milliwatts as watts, or nil if it can't be real.
    static func plausibleSystemWatts(milliwatts: Int64) -> Double? {
        let watts = Double(milliwatts) / 1000
        return watts > 0 && watts <= maxPlausibleWatts ? watts : nil
    }

    /// The whole Mac's draw in watts from the battery gauge, or nil when it can't be told.
    ///
    /// On battery the gauge's "system load" is exactly what the Mac uses (it matches the battery's own
    /// volts x amps). Plugged in and charging it is not: it also counts the power going into the
    /// battery, so a Mac using 15 W and charging at 38 W read 80 W on a 73 W adapter. There, what the
    /// Mac itself uses can't be told apart from the charge, so nothing is reported. Plugged in with the
    /// battery idle (full), the adapter's output is the Mac's draw.
    static func wholeMacWatts(onBattery: Bool, loadMilliwatts: Int64?, adapterMilliwatts: Int64?,
                              batteryMilliamps: Int64?) -> Double? {
        if onBattery { return loadMilliwatts.flatMap(plausibleSystemWatts(milliwatts:)) }
        guard let milliamps = batteryMilliamps, abs(milliamps) < 100 else { return nil }
        return adapterMilliwatts.flatMap(plausibleSystemWatts(milliwatts:))
    }

    private struct Window {
        var end: Date
        var seconds: Double
        var joules: [String: Double]
        var gpuSeconds: [String: Double]
        var systemJoules: Double?
        var onBattery: Bool
        /// The chip's own energy in the window, when both ends had counters.
        var chipJoules: ChipEnergy?
    }

    /// The gauge's figures lag a plug or unplug by up to half a minute (right after unplugging, a
    /// Mac using 13 W read 31 W), so its numbers aren't used until this long after the change.
    static let gaugeSettleSeconds: Double = 60

    private var previous: PowerReading?
    private var sourceChangedAt: Date?
    private var windows: [Window] = []
    private var names: [String: AppGroup] = [:]
    private var usedJoules: [String: Double] = [:]
    private var since: Date?
    private var heavyID: String?
    private(set) var snapshot = AppPowerSnapshot()
    /// What was thrown away and why, for the log (see AppPowerMonitor).
    private var rejections: [String] = []

    mutating func takeRejections() -> [String] {
        defer { rejections.removeAll() }
        return rejections
    }

    private mutating func reject(_ message: String) {
        if rejections.count < 10 { rejections.append(message) }
    }

    /// Feed one reading. The first only sets the baseline.
    mutating func ingest(_ reading: PowerReading, selfID: String? = nil) {
        defer { previous = reading }
        guard let before = previous else {
            if reading.onBattery { since = reading.time }
            return
        }
        let seconds = reading.time.timeIntervalSince(before.time)
        guard seconds >= 1 else { return }
        if reading.onBattery != before.onBattery { sourceChangedAt = reading.time }
        // Both ends of the window must be after the gauge has caught up with the change.
        let gaugeSettled = sourceChangedAt.map { before.time >= $0.addingTimeInterval(Self.gaugeSettleSeconds) } ?? true

        // Energy per app: each process's increase, added to its app.
        var joules: [String: Double] = [:]
        for (pid, now) in reading.energyNJ {
            guard let group = reading.groups[pid] else { continue }
            names[group.id] = group
            // A process that wasn't there before has used all of its energy inside the window;
            // one whose counter went backwards is a recycled pid, treated the same way.
            let delta: UInt64
            if let old = before.energyNJ[pid], now >= old { delta = now - old } else { delta = now }
            guard delta > 0 else { continue }
            let used = Double(delta) / 1e9
            // One process can't use more than the whole machine could: that's a corrupt counter.
            guard used / seconds <= Self.maxPlausibleWatts else {
                reject("ignored an impossible energy reading for \(group.name): \(delta) nJ in \(Int(seconds)) s")
                continue
            }
            joules[group.id, default: 0] += used
        }

        var gpuSeconds: [String: Double] = [:]
        for (pid, now) in reading.gpuNS {
            guard let group = reading.groups[pid] else { continue }
            names[group.id] = group
            let delta: UInt64
            if let old = before.gpuNS[pid], now >= old { delta = now - old } else { delta = 0 }
            guard delta > 0 else { continue }
            let busy = Double(delta) / 1e9
            // Graphics time can't outrun the clock by more than the number of engines.
            guard busy <= seconds * 32 else {
                reject("ignored an impossible graphics time for \(group.name): \(delta) ns in \(Int(seconds)) s")
                continue
            }
            gpuSeconds[group.id, default: 0] += busy
        }

        // The whole Mac's energy in the same window (battery gauge accumulators, milliwatts).
        // A figure that can't be real is skipped (the window then has no system figure), never used.
        var systemJoules: Double?
        if gaugeSettled, let accNow = reading.loadAccumulator, let accOld = before.loadAccumulator,
           let countNow = reading.loadCount, let countOld = before.loadCount,
           countNow > countOld, accNow >= accOld {
            let averageMilliwatts = Double(accNow - accOld) / Double(countNow - countOld)
            if averageMilliwatts > 0 && averageMilliwatts / 1000 <= Self.maxPlausibleWatts {
                systemJoules = averageMilliwatts / 1000 * seconds
            } else {
                reject("ignored an impossible gauge average: load \(accOld)->\(accNow), ticks \(countOld)->\(countNow)")
            }
        }
        if gaugeSettled, systemJoules == nil, let watts = reading.loadNowWatts {
            if watts > 0 && watts <= Self.maxPlausibleWatts {
                systemJoules = watts * seconds
            } else {
                reject("ignored an impossible instant load: \(watts) W")
            }
        }

        // The chip's own energy in the window. Counters only go up; one that doesn't, or that implies
        // more power than any Mac could draw, is a glitch and the window simply has no chip figure.
        var chipJoules: ChipEnergy?
        if let now = reading.chip, let old = before.chip {
            let delta = ChipEnergy(cpu: now.cpu - old.cpu, gpu: now.gpu - old.gpu,
                                   neural: now.neural - old.neural, memory: now.memory - old.memory)
            let parts = [delta.cpu, delta.gpu, delta.neural, delta.memory]
            if parts.allSatisfy({ $0.isFinite && $0 >= 0 }) && parts.reduce(0, +) / seconds <= Self.maxPlausibleWatts {
                chipJoules = delta
            } else {
                reject("ignored impossible chip energy counters: \(parts) J in \(Int(seconds)) s")
            }
        }

        windows.append(Window(end: reading.time, seconds: seconds, joules: joules, gpuSeconds: gpuSeconds,
                              systemJoules: systemJoules, onBattery: reading.onBattery, chipJoules: chipJoules))
        windows.removeAll { reading.time.timeIntervalSince($0.end) > Self.windowSeconds }

        // "Since unplugged": counts only while on battery, starts over after a charge.
        if reading.onBattery {
            if since == nil { since = before.time }
            for (id, j) in joules { usedJoules[id, default: 0] += j }
        } else {
            since = nil
            usedJoules.removeAll()
        }

        snapshot = makeSnapshot(latest: reading, selfID: selfID)
    }

    private mutating func makeSnapshot(latest: PowerReading, selfID: String?) -> AppPowerSnapshot {
        let span = windows.reduce(0) { $0 + $1.seconds }
        guard span > 0 else { return AppPowerSnapshot() }

        var joules: [String: Double] = [:]
        var gpu: [String: Double] = [:]
        var system = 0.0, systemSeen = 0.0
        var chip = ChipEnergy(), chipSeen = 0.0, appJoulesWithChip = 0.0
        for window in windows {
            for (id, j) in window.joules { joules[id, default: 0] += j }
            for (id, g) in window.gpuSeconds { gpu[id, default: 0] += g }
            if let s = window.systemJoules { system += s; systemSeen += window.seconds }
            if let c = window.chipJoules {
                chip.cpu += c.cpu; chip.gpu += c.gpu; chip.neural += c.neural; chip.memory += c.memory
                chipSeen += window.seconds
                appJoulesWithChip += window.joules.values.reduce(0, +)
            }
        }

        // Scale the apps up to the chip's processor total (never down, and by at most appScaleLimit).
        let scale: Double = (chipSeen > 0 && appJoulesWithChip > 0)
            ? min(Self.appScaleLimit, max(1, chip.cpu / appJoulesWithChip)) : 1

        let anyEnergy = joules.values.contains { $0 > 0 }
        // Only what's still running: an app that was quit stops being listed or called out at once,
        // though its energy still counts in the totals for the window it was running in.
        let running = Set(latest.groups.values.map(\.id))
        var apps: [AppEntry] = joules.compactMap { id, j in
            let watts = j / span * scale
            let gpuBusy = min(1, (gpu[id] ?? 0) / span)
            guard running.contains(id), watts >= Self.listFloorWatts || gpuBusy >= 0.05,
                  let group = names[id] else { return nil }
            return AppEntry(id: id, name: group.name, path: group.path, watts: watts, gpuBusy: gpuBusy,
                            usedWh: (usedJoules[id] ?? 0) * scale / 3600)
        }
        // Apps that only used the graphics chip (no processor energy to speak of) still count.
        for (id, g) in gpu where joules[id] == nil && g / span >= 0.05 {
            guard running.contains(id), let group = names[id] else { continue }
            apps.append(AppEntry(id: id, name: group.name, path: group.path, watts: 0,
                                 gpuBusy: min(1, g / span), usedWh: 0))
        }
        apps.sort { ($0.watts, $0.gpuBusy) > ($1.watts, $1.gpuBusy) }

        let appsWatts = joules.values.reduce(0, +) / span * scale
        var systemWatts: Double? = systemSeen > 0 ? system / systemSeen : nil
        if let w = systemWatts, !(w.isFinite && w > 0 && w <= Self.maxPlausibleWatts) { systemWatts = nil }
        let onBattery = latest.onBattery

        var result = AppPowerSnapshot(
            apps: apps, appsWatts: appsWatts, systemWatts: systemWatts,
            gpuUtilization: latest.gpuUtilization, onBattery: onBattery,
            since: since, batteryWh: latest.batteryWh, heavy: nil, available: anyEnergy
        )
        if chipSeen > 0 {
            result.chip = ChipWatts(cpu: chip.cpu / chipSeen, gpu: chip.gpu / chipSeen,
                                    neural: chip.neural / chipSeen, memory: chip.memory / chipSeen)
            // "Background" is measured against the apps over the very same windows as the chip.
            result.appsWatts = appJoulesWithChip / chipSeen * scale
            result.appScale = scale
        }
        result.heavy = pickHeavy(apps: apps, systemWatts: systemWatts, gpuUtilization: latest.gpuUtilization,
                                 onBattery: onBattery, selfID: selfID)
        return result
    }

    /// The one app to call out, with hysteresis so the alert doesn't blink on and off.
    private mutating func pickHeavy(apps: [AppEntry], systemWatts: Double?, gpuUtilization: Int?,
                                    onBattery: Bool, selfID: String?) -> HeavyApp? {
        let candidates = apps.filter { $0.id != selfID }
        let gpuLoad = Double(gpuUtilization ?? 0) / 100

        func heavy(_ app: AppEntry) -> Bool {
            let wasHeavy = app.id == heavyID
            let cpu = app.watts >= (wasHeavy ? Self.heavyExitWatts : Self.heavyEnterWatts)
            // Graphics-heavy: the chip is busy and this app is most of the reason.
            let gpu = gpuLoad >= (wasHeavy ? Self.heavyGPUExit : Self.heavyGPUEnter)
                && app.gpuBusy >= (wasHeavy ? 0.25 : 0.35)
                && app.gpuBusy >= (candidates.map(\.gpuBusy).max() ?? 0) * 0.6
            return cpu || gpu
        }

        // Prefer the current one while it still qualifies, else the busiest that does.
        let chosen = candidates.first(where: { $0.id == heavyID && heavy($0) })
            ?? candidates.first(where: heavy)
        heavyID = chosen?.id
        guard let chosen else { return nil }
        let share = (onBattery ? systemWatts : nil).flatMap { $0 > 0 && chosen.watts > 0 ? min(1, chosen.watts / $0) : nil }
        return HeavyApp(id: chosen.id, name: chosen.name, path: chosen.path, watts: chosen.watts,
                        gpuBusy: chosen.gpuBusy >= 0.05 ? chosen.gpuBusy : nil,
                        drainShare: share, onBattery: onBattery)
    }

    mutating func reset() {
        previous = nil
        sourceChangedAt = nil
        windows.removeAll()
        usedJoules.removeAll()
        since = nil
        heavyID = nil
        snapshot = AppPowerSnapshot()
    }
}

// MARK: - Running it

/// Samples every minute in the background (a sweep costs about 2 ms) and again whenever the
/// panel opens or refresh is pressed.
@MainActor
final class AppPowerMonitor: ObservableObject {
    @Published private(set) var snapshot = AppPowerSnapshot()

    private var tracker = AppPowerTracker()
    private var timer: Timer?
    private var lastSample = Date.distantPast
    private let queue = DispatchQueue(label: "batty.app-power", qos: .utility)
    /// Batty's own bundle path, so it never accuses itself.
    private let selfID = Bundle.main.bundlePath

    func start() {
        sample(force: true)
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sample(force: true) }
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Fresh numbers now, unless one was taken in the last few seconds (a window too short to mean anything).
    func sampleIfStale() { sample(force: false) }

    private func sample(force: Bool) {
        let now = Date()
        guard force || now.timeIntervalSince(lastSample) >= 8 else { return }
        lastSample = now
        queue.async { [weak self] in
            let reading = PowerScanner.read(now: now)
            DispatchQueue.main.async {
                guard let self else { return }
                self.tracker.ingest(reading, selfID: self.selfID)
                for message in self.tracker.takeRejections() { Diagnostics.log(message) }
                if self.tracker.snapshot != self.snapshot { self.snapshot = self.tracker.snapshot }
            }
        }
    }

    /// Test and preview hook.
    func setSnapshot(_ value: AppPowerSnapshot) { snapshot = value }
}

extension AppPowerSnapshot {
    /// Made-up numbers for previews and screenshots.
    static func sample(heavy: Bool = true) -> AppPowerSnapshot {
        let blender = AppEntry(id: "/Applications/Blender.app", name: "Blender", path: "/Applications/Blender.app",
                               watts: 11.8, gpuBusy: 0.82, usedWh: 9.6)
        let apps = [
            heavy ? blender : AppEntry(id: "x", name: "Safari", path: "/Applications/Safari.app", watts: 1.9, gpuBusy: 0.06, usedWh: 1.4),
            AppEntry(id: "/Applications/Xcode.app", name: "Xcode", path: "/Applications/Xcode.app", watts: 1.6, gpuBusy: 0, usedWh: 2.1),
            AppEntry(id: "/Applications/Slack.app", name: "Slack", path: "/Applications/Slack.app", watts: 0.7, gpuBusy: 0, usedWh: 0.9),
            AppEntry(id: "/Applications/Spotify.app", name: "Spotify", path: "/Applications/Spotify.app", watts: 0.4, gpuBusy: 0, usedWh: 0.5),
            AppEntry(id: "process:node", name: "node", path: nil, watts: 0.3, gpuBusy: 0, usedWh: 0.4),
        ]
        var snapshot = AppPowerSnapshot(
            apps: apps, appsWatts: apps.reduce(0) { $0 + $1.watts }, systemWatts: heavy ? 24.0 : 11.2,
            gpuUtilization: heavy ? 84 : 9, onBattery: true,
            since: Date().addingTimeInterval(-3 * 3600), batteryWh: 83.5, heavy: nil, available: true
        )
        snapshot.chip = ChipWatts(cpu: snapshot.appsWatts + 0.8, gpu: heavy ? 1.8 : 0.4, neural: 0, memory: heavy ? 1.1 : 0.9)
        if heavy {
            snapshot.heavy = HeavyApp(id: blender.id, name: blender.name, path: blender.path, watts: blender.watts,
                                      gpuBusy: blender.gpuBusy, drainShare: 0.61, onBattery: true)
        }
        return snapshot
    }
}
