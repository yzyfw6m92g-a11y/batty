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
    /// The part of `watts` that is its share of the graphics chip's energy (the chip's own counter,
    /// split by how long each app kept the graphics chip busy). 0 where the chip has no counters.
    var gpuWatts: Double = 0
    /// Share of the graphics chip's time it used in that window (0...1).
    var gpuBusy: Double
    /// Energy used since the Mac was unplugged (or since Batron started), in watt-hours.
    var usedWh: Double
    /// Share of its energy (0...1) that came from short-lived processes it started (a build's
    /// compiler runs), counted through its "children" total.
    var startedShare: Double = 0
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
    /// Graphics-chip power that is counted inside the apps' figures (so not in "Graphics & memory").
    var appsGraphicsWatts = 0.0
    /// How many seconds the figures really cover (the chosen window, or less right after launch).
    var coveredSeconds = 0.0

    /// Processor energy that belongs to no listed app: macOS itself, system services and the
    /// processes macOS doesn't let Batron look at. Only known with the chip's counters.
    var backgroundWatts: Double? {
        guard let chip, chip.cpu.isFinite, appsWatts.isFinite else { return nil }
        return max(0, chip.cpu - appsWatts)
    }

    /// Graphics, neural engine and memory, from the chip's counters.
    var graphicsAndMemoryWatts: Double? { chip.map { max(0, $0.graphicsAndMemory - appsGraphicsWatts) } }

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
    /// The battery's own charge counter (mAh) and voltage (mV). On battery, the energy the Mac used
    /// between two readings is the charge that left it times the voltage: the gauge's coulomb counter,
    /// exact over any stretch. (Its "system load" figure can't be used: it wraps past 32.7 W.)
    var chargeMilliampHours: Double?
    var batteryMillivolts: Double?
    /// The Mac's draw right now: battery volts x amps on battery, the adapter's output when plugged in
    /// with the battery idle; nil while charging (see `AppPowerTracker.wholeMacWatts`).
    var loadNowWatts: Double?
    var onBattery: Bool
    /// The whole Mac's draw for the energy log: `loadNowWatts`, or while charging the charger's
    /// input less what goes into the battery (an estimate; nil when neither can be told).
    var energyWatts: Double? = nil
    var batteryWh: Double?
    /// Newly seen processes only: which app each belongs to.
    var groups: [pid_t: AppGroup]
    /// The chip's own energy counters (nil where unavailable).
    var chip: ChipEnergy? = nil
    /// Per process: its own processor time, the time of the children it has already waited for
    /// (seconds), and its parent. A compiler run that starts and ends between two readings is never
    /// seen itself, but its time lands in its parent's children total.
    var cpuSeconds: [pid_t: Double] = [:]
    var childSeconds: [pid_t: Double] = [:]
    var parents: [pid_t: pid_t] = [:]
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

        var cpu: [pid_t: Double] = [:], children: [pid_t: Double] = [:], parents: [pid_t: pid_t] = [:]
        for pid in pids.prefix(count) where pid > 0 {
            guard let usage = usage(pid) else { continue }
            energy[pid] = usage.energyNJ
            cpu[pid] = usage.cpuSeconds
            children[pid] = usage.childSeconds
            if let parent = parent(of: pid) { parents[pid] = parent }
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
        let gauge = batteryGauge(onBattery: onBattery)
        return PowerReading(
            time: now, energyNJ: energy, gpuNS: gpu.perPid, gpuUtilization: gpu.utilization,
            chargeMilliampHours: gauge.milliampHours, batteryMillivolts: gauge.millivolts, loadNowWatts: gauge.watts,
            onBattery: onBattery, energyWatts: gauge.energyWatts, batteryWh: batteryCapacityWh(),
            groups: alive, chip: ChipMeter.read(),
            cpuSeconds: cpu, childSeconds: children, parents: parents
        )
    }

    // MARK: Processes

    /// Processor times in rusage are in machine ticks, not nanoseconds (125/3 ns each on Apple silicon).
    private static let secondsPerTick: Double = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return timebase.denom == 0 ? 1e-9 : Double(timebase.numer) / Double(timebase.denom) / 1e9
    }()

    private static func usage(_ pid: pid_t) -> (energyNJ: UInt64, cpuSeconds: Double, childSeconds: Double)? {
        var info = rusage_info_v6()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V6, $0)
            }
        }
        guard result == 0 else { return nil }
        let own = Double(info.ri_user_time &+ info.ri_system_time) * secondsPerTick
        let reaped = Double(info.ri_child_user_time &+ info.ri_child_system_time) * secondsPerTick
        return (info.ri_energy_nj, own, reaped)
    }

    private static func parent(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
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

    /// The battery's charge counter, voltage, and the Mac's draw right now.
    private static func batteryGauge(onBattery: Bool) -> (milliampHours: Double?, millivolts: Double?, watts: Double?, energyWatts: Double?) {
        let service = smartBattery()
        guard service != 0 else { return (nil, nil, nil, nil) }
        defer { IOObjectRelease(service) }
        // Signed: the current is negative while discharging (ioreg prints it as a huge unsigned number).
        func number(_ key: String) -> Int64? {
            (IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber)?.int64Value
        }
        let telemetry = IORegistryEntryCreateCFProperty(service, "PowerTelemetryData" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any]
        let adapter = (telemetry?["SystemPowerIn"] as? NSNumber)?.int64Value
        let millivolts = number("Voltage")
        let milliamps = number("Amperage")
        let watts = AppPowerTracker.wholeMacWatts(onBattery: onBattery, batteryMillivolts: millivolts,
                                                  batteryMilliamps: milliamps, adapterMilliwatts: adapter)
        let energy = watts ?? AppPowerTracker.chargingMacWatts(onBattery: onBattery, batteryMillivolts: millivolts,
                                                              batteryMilliamps: milliamps, adapterMilliwatts: adapter)
        let charge = number("AppleRawCurrentCapacity").flatMap { $0 > 0 ? Double($0) : nil }
        return (onBattery ? charge : nil, millivolts.flatMap { $0 > 0 ? Double($0) : nil }, watts, energy)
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
    /// How much history is kept, for the longest window that can be shown.
    static let historySeconds: Double = 900
    /// An app becomes heavy at this many watts, and stays heavy until it falls under the lower mark.
    static let heavyEnterWatts = 3.0
    static let heavyExitWatts = 2.0
    /// Graphics: the chip must be this busy, with one app taking most of it.
    static let heavyGPUEnter = 0.50
    static let heavyGPUExit = 0.35
    /// macOS's per-app energy estimates run low against the chip's own processor counter: measured
    /// 60-71% under load and 49-68% idle (the rest is shared cluster power, kernel work and processes
    /// Batron can't read). With the chip's counter available the apps are scaled up to match it, but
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

    /// The whole Mac's draw in watts right now, or nil when it can't be told.
    ///
    /// On battery: the battery's volts x amps (the current is negative while it drains). Not the gauge's
    /// "SystemLoad" figure: that is a 16-bit number that wraps past 32.7 W (a Mac draining 60.1 W
    /// during a build read -5.4 W). Plugged in and charging, what the Mac uses can't be told apart from
    /// the charge (the gauge read 80 W on a 73 W adapter), so nothing is reported. Plugged in with the
    /// battery idle (full), the adapter's output is the Mac's draw.
    static func wholeMacWatts(onBattery: Bool, batteryMillivolts: Int64?, batteryMilliamps: Int64?,
                              adapterMilliwatts: Int64?) -> Double? {
        if onBattery {
            guard let volts = batteryMillivolts, let amps = batteryMilliamps, volts > 0, amps < 0 else { return nil }
            return plausibleSystemWatts(milliwatts: -amps * volts / 1000)
        }
        guard let milliamps = batteryMilliamps, abs(milliamps) < 100 else { return nil }
        return adapterMilliwatts.flatMap(plausibleSystemWatts(milliwatts:))
    }

    /// While charging: the charger's input less the power going into the battery. Good enough to add
    /// up energy over hours (it includes the charger's own losses inside the Mac), not to blame apps.
    static func chargingMacWatts(onBattery: Bool, batteryMillivolts: Int64?, batteryMilliamps: Int64?,
                                 adapterMilliwatts: Int64?) -> Double? {
        guard !onBattery, let adapter = adapterMilliwatts, adapter > 0 else { return nil }
        let charging = max(0, (batteryMilliamps ?? 0)) * max(0, (batteryMillivolts ?? 0)) / 1000
        return plausibleSystemWatts(milliwatts: adapter - charging)
    }

    /// Energy per second of processor time, for the time of processes that came and went between two
    /// readings, when there's too little live work in a window to measure it.
    static let defaultJoulesPerCPUSecond = 2.0

    private struct Window {
        var end: Date
        var seconds: Double
        var joules: [String: Double]
        var gpuSeconds: [String: Double]
        var systemJoules: Double?
        var onBattery: Bool
        /// The chip's own energy in the window, when both ends had counters.
        var chipJoules: ChipEnergy?
        /// Per app: the part of `joules` that came from processes it started and has already waited for.
        var startedJoules: [String: Double] = [:]
        /// Per app: its share of the graphics chip's energy in the window (not part of `joules`).
        var gpuJoules: [String: Double] = [:]
        /// `systemJoules` came from the battery's charge counter (exact over minutes, but it moves in
        /// steps of about 43 J, too coarse for a few seconds).
        var systemFromCharge = false
        /// The same stretch from the instant readings at both ends (volts x amps).
        var instantJoules: Double?
    }

    /// The gauge's figures lag a plug or unplug by up to half a minute (right after unplugging, a
    /// Mac using 13 W read 31 W), so its numbers aren't used until this long after the change.
    static let gaugeSettleSeconds: Double = 60

    private var previous: PowerReading?
    private var sourceChangedAt: Date?
    private var joulesPerCPUSecond: Double?
    /// Per app: the energy per processor-second its started processes were last measured at.
    private var startedRates: [String: Double] = [:]
    private var windows: [Window] = []
    private var names: [String: AppGroup] = [:]
    private var usedJoules: [String: Double] = [:]
    /// The part of `usedJoules` from processes an app started that came and went between readings.
    private var usedStartedJoules: [String: Double] = [:]
    private var since: Date?
    private var heavyID: String?
    private(set) var snapshot = AppPowerSnapshot()
    /// The same over the fixed 3 minutes: what the heavy-app alert and the phones go by, whatever
    /// window is on show.
    private(set) var steady = AppPowerSnapshot()
    /// How far back `snapshot` looks: 0 means only the newest reading.
    private(set) var displaySeconds: Double = AppPowerTracker.windowSeconds
    private var usedGPUJoules: [String: Double] = [:]
    private var latestReading: PowerReading?
    private var latestSelfID: String?
    /// What was thrown away and why, for the log (see AppPowerMonitor).
    private var rejections: [String] = []

    mutating func takeRejections() -> [String] {
        defer { rejections.removeAll() }
        return rejections
    }

    private mutating func reject(_ message: String) {
        if rejections.count < 10 { rejections.append(message) }
    }

    /// Chooses the window on show and redoes the figures for it at once.
    mutating func setDisplay(seconds: Double) {
        displaySeconds = max(0, min(Self.historySeconds, seconds))
        if let latestReading { refreshSnapshots(latest: latestReading, selfID: latestSelfID) }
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
        var liveJoules = 0.0, liveCPU = 0.0
        var descendantJoules: [pid_t: Double] = [:], descendantCPU: [pid_t: Double] = [:]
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
            if let cpuNow = reading.cpuSeconds[pid] {
                let cpuOld = before.cpuSeconds[pid].flatMap { cpuNow >= $0 ? $0 : nil } ?? 0
                let cpu = cpuNow - cpuOld
                liveJoules += used
                liveCPU += cpu
                // Also credit it to every ancestor: what a build tool's running compiler processes burn
                // per second of processor is the best guide to what its finished ones burned.
                var ancestor = reading.parents[pid]
                var hops = 0
                while let a = ancestor, a > 1, hops < 16 {
                    descendantJoules[a, default: 0] += used
                    descendantCPU[a, default: 0] += cpu
                    ancestor = reading.parents[a]
                    hops += 1
                }
            }
        }

        // Processes that started and ended between the two readings (a build runs thousands of
        // one-second compiler processes) are never seen themselves. Their processor time shows up in
        // their parent's children total once it has waited for them; it is turned into energy at the
        // rate that parent's still-running descendants burn per second of processor (the same kind of
        // work, on the same kind of core), else what this app's last such rate was, else everything
        // live. (Everything live alone undercounts: idle apps on the efficiency cores drag it down; a
        // compile loop costs about 4.4 J per processor-second on this Mac, an idle app well under 1.)
        if liveCPU >= 0.5 { joulesPerCPUSecond = liveJoules / liveCPU }
        let overallRate = joulesPerCPUSecond ?? Self.defaultJoulesPerCPUSecond
        // A process that was seen last time and is gone now was already counted up to then: take that
        // off the children total of its nearest ancestor still running, which now includes all of it.
        var alreadyCounted: [pid_t: Double] = [:]
        for (pid, cpu) in before.cpuSeconds where reading.cpuSeconds[pid] == nil {
            var ancestor = before.parents[pid]
            var hops = 0
            while let a = ancestor, reading.cpuSeconds[a] == nil, hops < 32 { ancestor = before.parents[a]; hops += 1 }
            if let a = ancestor, reading.cpuSeconds[a] != nil {
                alreadyCounted[a, default: 0] += cpu + (before.childSeconds[pid] ?? 0)
            }
        }
        var startedJoules: [String: Double] = [:]
        for (pid, childNow) in reading.childSeconds {
            guard let group = reading.groups[pid] else { continue }
            // New since last time (or a recycled pid): everything its children used is new.
            let childOld = before.childSeconds[pid].flatMap { childNow >= $0 ? $0 : nil } ?? 0
            let grown = childNow - childOld - (alreadyCounted[pid] ?? 0)
            guard grown > 0.001 else { continue }
            // More processor time than the Mac has cores for the window is a corrupt counter.
            guard grown <= seconds * 64 else {
                reject("ignored an impossible children's time for \(group.name): \(grown) s in \(Int(seconds)) s")
                continue
            }
            let rate: Double
            if let cpu = descendantCPU[pid], cpu >= 0.2, let j = descendantJoules[pid], j > 0 {
                rate = j / cpu
                startedRates[group.id] = rate
            } else {
                rate = startedRates[group.id] ?? overallRate
            }
            let used = grown * rate
            joules[group.id, default: 0] += used
            startedJoules[group.id, default: 0] += used
        }

        var gpuSeconds: [String: Double] = [:]
        var gpuSecondsOfAll = 0.0   // also processes that belong to no listed app
        for (pid, now) in reading.gpuNS {
            let delta: UInt64
            if let old = before.gpuNS[pid], now >= old { delta = now - old } else { delta = 0 }
            guard delta > 0 else { continue }
            let busy = Double(delta) / 1e9
            if busy <= seconds * 32 { gpuSecondsOfAll += busy }
            guard let group = reading.groups[pid] else { continue }
            names[group.id] = group
            // Graphics time can't outrun the clock by more than the number of engines.
            guard busy <= seconds * 32 else {
                reject("ignored an impossible graphics time for \(group.name): \(delta) ns in \(Int(seconds)) s")
                continue
            }
            gpuSeconds[group.id, default: 0] += busy
        }

        // The whole Mac's energy in the same window. On battery: the charge that left it times the
        // voltage (the gauge's coulomb counter; over several windows the counter's 1 mAh steps cancel out).
        // Otherwise, or if the counter misbehaves: the instant readings at both ends.
        // A figure that can't be real is skipped (the window then has no system figure), never used.
        var systemJoules: Double?
        var systemFromCharge = false, instantJoules: Double?
        if gaugeSettled, before.onBattery, reading.onBattery,
           let chargeOld = before.chargeMilliampHours, let chargeNow = reading.chargeMilliampHours,
           let voltsOld = before.batteryMillivolts, let voltsNow = reading.batteryMillivolts {
            let joules = (chargeOld - chargeNow) * (voltsOld + voltsNow) / 2 / 1000 * 3.6
            if joules >= 0 && joules / seconds <= Self.maxPlausibleWatts {
                systemJoules = joules
                systemFromCharge = true
            } else {
                reject("ignored a battery charge counter that moved \(chargeOld) -> \(chargeNow) mAh in \(Int(seconds)) s on battery")
            }
        }
        if gaugeSettled, let now = reading.loadNowWatts {
            if now > 0 && now <= Self.maxPlausibleWatts {
                let start = before.loadNowWatts.flatMap { $0 > 0 && $0 <= Self.maxPlausibleWatts ? $0 : nil } ?? now
                instantJoules = (start + now) / 2 * seconds
                if systemJoules == nil { systemJoules = instantJoules }
            } else if systemJoules == nil {
                reject("ignored an impossible instant load: \(now) W")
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

        // The graphics chip's energy, shared out by how long each app kept it busy. (A share of it
        // goes to processes with no app, like the window server when it can't be read: that stays
        // in "Graphics & memory".)
        var gpuJoules: [String: Double] = [:]
        if let chipJoules, chipJoules.gpu > 0, gpuSecondsOfAll > 0 {
            for (id, busy) in gpuSeconds { gpuJoules[id] = chipJoules.gpu * min(1, busy / gpuSecondsOfAll) }
        }

        windows.append(Window(end: reading.time, seconds: seconds, joules: joules, gpuSeconds: gpuSeconds,
                              systemJoules: systemJoules, onBattery: reading.onBattery, chipJoules: chipJoules,
                              startedJoules: startedJoules, gpuJoules: gpuJoules,
                              systemFromCharge: systemFromCharge, instantJoules: instantJoules))
        windows.removeAll { reading.time.timeIntervalSince($0.end) > Self.historySeconds }

        // "Since unplugged": counts only while on battery, starts over after a charge.
        if reading.onBattery {
            if since == nil { since = before.time }
            for (id, j) in joules { usedJoules[id, default: 0] += j }
            for (id, j) in startedJoules { usedStartedJoules[id, default: 0] += j }
            for (id, j) in gpuJoules { usedGPUJoules[id, default: 0] += j }
        } else {
            since = nil
            usedJoules.removeAll()
            usedStartedJoules.removeAll()
            usedGPUJoules.removeAll()
        }

        latestReading = reading
        latestSelfID = selfID
        refreshSnapshots(latest: reading, selfID: selfID)
    }

    /// The alert is always judged on the steady 3 minutes, so it doesn't change with the window on show.
    private mutating func refreshSnapshots(latest: PowerReading, selfID: String?) {
        var steady = makeSnapshot(latest: latest, seconds: Self.windowSeconds)
        steady.heavy = pickHeavy(apps: steady.apps, systemWatts: steady.systemWatts, gpuUtilization: latest.gpuUtilization,
                                 onBattery: latest.onBattery, selfID: selfID)
        self.steady = steady
        if displaySeconds == Self.windowSeconds {
            snapshot = steady
        } else {
            var shown = makeSnapshot(latest: latest, seconds: displaySeconds)
            shown.heavy = steady.heavy
            snapshot = shown
        }
    }

    private func makeSnapshot(latest: PowerReading, seconds: Double) -> AppPowerSnapshot {
        // The newest readings that reach back `seconds` (always at least the newest one).
        // A reading counts when the stretch it covers starts inside the window (a second's slack for
        // timers that fire a little early or late).
        let newest = self.windows.last?.end
        let windows = self.windows.filter {
            $0.end == newest || latest.time.timeIntervalSince($0.end) + $0.seconds <= seconds + 1
        }
        let span = windows.reduce(0) { $0 + $1.seconds }
        guard span > 0 else { return AppPowerSnapshot() }

        var joules: [String: Double] = [:]
        var started: [String: Double] = [:]
        var gpu: [String: Double] = [:]
        var system = 0.0, systemSeen = 0.0
        var chargeSeconds = 0.0, instant = 0.0, instantSeen = 0.0
        var gpuJoules: [String: Double] = [:]
        var chip = ChipEnergy(), chipSeen = 0.0, liveWithChip = 0.0, startedWithChip = 0.0
        for window in windows {
            for (id, j) in window.joules { joules[id, default: 0] += j }
            for (id, g) in window.gpuSeconds { gpu[id, default: 0] += g }
            for (id, j) in window.startedJoules { started[id, default: 0] += j }
            if let s = window.systemJoules { system += s; systemSeen += window.seconds }
            if window.systemFromCharge { chargeSeconds += window.seconds }
            if let i = window.instantJoules { instant += i; instantSeen += window.seconds }
            for (id, j) in window.gpuJoules { gpuJoules[id, default: 0] += j }
            if let c = window.chipJoules {
                chip.cpu += c.cpu; chip.gpu += c.gpu; chip.neural += c.neural; chip.memory += c.memory
                chipSeen += window.seconds
                let startedHere = window.startedJoules.values.reduce(0, +)
                startedWithChip += startedHere
                liveWithChip += max(0, window.joules.values.reduce(0, +) - startedHere)
            }
        }

        // Scale what was read from running processes up to the chip's processor total (never down, and by
        // at most appScaleLimit). The estimate for processes that came and went between readings is left
        // as it is: it's already priced at what the build's own running processes were measured to burn,
        // and scaling it as well overshot (four parallel compiles: estimate 13.5 W against the chip's
        // +15 W; scaled, 20 W), because the scale then hands macOS's unreadable services to the build.
        let scale: Double = (chipSeen > 0 && liveWithChip > 0)
            ? min(Self.appScaleLimit, max(1, (chip.cpu - startedWithChip) / liveWithChip)) : 1
        /// An app's energy with only its live part scaled.
        func scaled(_ total: Double, started: Double) -> Double {
            let startedPart = min(max(0, started), total)
            return (total - startedPart) * scale + startedPart
        }

        let anyEnergy = joules.values.contains { $0 > 0 }
        // Only what's still running: an app that was quit stops being listed or called out at once,
        // though its energy still counts in the totals for the window it was running in.
        let running = Set(latest.groups.values.map(\.id))
        // An app's graphics share is spread over the stretch the chip's counters cover.
        func gpuWatts(_ id: String) -> Double { chipSeen > 0 ? (gpuJoules[id] ?? 0) / chipSeen : 0 }
        var apps: [AppEntry] = joules.compactMap { id, j in
            let graphics = gpuWatts(id)
            let watts = scaled(j, started: started[id] ?? 0) / span + graphics
            let gpuBusy = min(1, (gpu[id] ?? 0) / span)
            guard running.contains(id), watts >= Self.listFloorWatts || gpuBusy >= 0.05,
                  let group = names[id] else { return nil }
            return AppEntry(id: id, name: group.name, path: group.path, watts: watts, gpuWatts: graphics, gpuBusy: gpuBusy,
                            usedWh: (scaled(usedJoules[id] ?? 0, started: usedStartedJoules[id] ?? 0) + (usedGPUJoules[id] ?? 0)) / 3600,
                            startedShare: j > 0 ? min(1, (started[id] ?? 0) / j) : 0)
        }
        // Apps that only used the graphics chip (no processor energy to speak of) still count.
        for (id, g) in gpu where joules[id] == nil && g / span >= 0.05 {
            guard running.contains(id), let group = names[id] else { continue }
            apps.append(AppEntry(id: id, name: group.name, path: group.path, watts: gpuWatts(id), gpuWatts: gpuWatts(id),
                                 gpuBusy: min(1, g / span), usedWh: (usedGPUJoules[id] ?? 0) / 3600))
        }
        apps.sort { ($0.watts, $0.gpuBusy) > ($1.watts, $1.gpuBusy) }

        let appsWatts = scaled(joules.values.reduce(0, +), started: started.values.reduce(0, +)) / span
        var systemWatts: Double? = systemSeen > 0 ? system / systemSeen : nil
        // Under a minute of charge-counter data the counter's steps are too coarse (one step is
        // about 43 J: 4 W over ten seconds): the instant readings are the better figure then.
        if chargeSeconds < 60, instantSeen > 0 { systemWatts = instant / instantSeen }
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
            result.appsWatts = (liveWithChip * scale + startedWithChip) / chipSeen
            result.appScale = scale
            result.appsGraphicsWatts = gpuJoules.values.reduce(0, +) / chipSeen
        }
        result.coveredSeconds = span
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
        joulesPerCPUSecond = nil
        startedRates.removeAll()
        windows.removeAll()
        usedJoules.removeAll()
        usedStartedJoules.removeAll()
        usedGPUJoules.removeAll()
        latestReading = nil
        since = nil
        heavyID = nil
        snapshot = AppPowerSnapshot()
        steady = AppPowerSnapshot()
    }
}

// MARK: - Running it

/// Samples every 15 seconds in the background and every 5 while the panel is open (a sweep costs a
/// few milliseconds), once a minute in Low Power Mode, and whenever refresh is pressed. Short-lived
/// processes are caught through their parents' totals whatever the pace, so the pace only sets how
/// fine the "Now" figure is, not how much is counted.
@MainActor
final class AppPowerMonitor: ObservableObject {
    /// The windows the panel offers, in seconds (0 = only the newest reading).
    static let windowChoices: [Int] = [0, 60, 300, 900]
    static let windowKey = "powerWindowSeconds"
    static var chosenWindow: Int {
        let stored = UserDefaults.standard.object(forKey: windowKey) as? Int
        return stored.flatMap { windowChoices.contains($0) ? $0 : nil } ?? 60
    }

    @Published private(set) var snapshot = AppPowerSnapshot()
    /// The steady 3-minute picture: what phones are told, whatever window is on show here.
    private(set) var steady = AppPowerSnapshot()

    /// The whole Mac's energy since start-up, over the last 24 hours and the last 7 days.
    @Published private(set) var energy = EnergySummary()
    private let energyStore = EnergyStore()

    init() { energy = energyStore.summary() }

    private var tracker = AppPowerTracker()
    private var timer: Timer?
    private var interval: TimeInterval = 15
    private var watching = false
    private var lastSample = Date.distantPast
    private let queue = DispatchQueue(label: "batron.app-power", qos: .utility)
    /// Batron's own bundle path, so it never accuses itself.
    private let selfID = Bundle.main.bundlePath

    func start() {
        tracker.setDisplay(seconds: Double(Self.chosenWindow))
        energy = energyStore.summary()
        sample(force: true)
        schedule()
    }

    /// The panel is open (true) or closed: sample faster while someone is looking.
    func setWatching(_ on: Bool) {
        guard watching != on else { return }
        watching = on
        schedule()
        if on {
            energy = energyStore.summary()
            publish()
            sample(force: false)
        }
    }

    /// The window the list shows changed: redo the figures now, from the readings already kept.
    func setWindow(seconds: Int) {
        UserDefaults.standard.set(seconds, forKey: Self.windowKey)
        tracker.setDisplay(seconds: Double(seconds))
        publish()
    }

    private func schedule() {
        timer?.invalidate()
        let interval: TimeInterval = watching ? 5 : ProcessInfo.processInfo.isLowPowerModeEnabled ? 60 : 15
        self.interval = interval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.sample(force: true)
                // Low Power Mode may have been switched since: keep the pace right.
                let wanted: TimeInterval = self.watching ? 5 : ProcessInfo.processInfo.isLowPowerModeEnabled ? 60 : 15
                if wanted != interval { self.schedule() }
            }
        }
        timer.tolerance = interval / 5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Fresh numbers now, unless one was taken in the last few seconds (a window too short to mean anything).
    func sampleIfStale() { sample(force: false) }

    private func sample(force: Bool) {
        let now = Date()
        guard now.timeIntervalSince(lastSample) >= (force ? 2 : 4) else { return }
        lastSample = now
        queue.async { [weak self] in
            let reading = PowerScanner.read(now: now)
            DispatchQueue.main.async {
                guard let self else { return }
                self.tracker.ingest(reading, selfID: self.selfID)
                if let watts = reading.energyWatts {
                    self.energyStore.add(watts: watts, now: reading.time, interval: self.interval)
                }
                if self.watching { self.energy = self.energyStore.summary() }
                for message in self.tracker.takeRejections() { Diagnostics.log(message) }
                self.publish()
            }
        }
    }

    private func publish() {
        steady = tracker.steady
        // With the panel closed nobody sees the list: only the alert (shown on phones and the
        // widget too) is worth redrawing for. The rest catches up when the panel opens.
        guard watching || tracker.snapshot.heavy != snapshot.heavy || !snapshot.available else { return }
        if tracker.snapshot != snapshot { snapshot = tracker.snapshot }
    }

    /// Test and preview hook.
    func setSnapshot(_ value: AppPowerSnapshot) { snapshot = value; steady = value }
    func setEnergy(_ value: EnergySummary) { energy = value }

    /// Batrón is quitting: keep the last minute of counting.
    func saveEnergy() { energyStore.save() }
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
