import Foundation

/// The energy log: the whole Mac's watts added up over time, since it started up, today and this
/// month, with 10-minute slots kept for a week for "the last 24 hours" and "the last 7 days".
/// Same layout as the Windows app's energy.json (plus a week of slots instead of a day), kept in
/// ~/Library/Application Support/Batron/energy.json so the totals survive the app restarting.
/// Plain value logic with no system calls, so it can be tested with made-up readings.
struct EnergyLog: Codable, Equatable {
    struct Slot: Codable, Equatable {
        var t: Int64          // unix seconds, a multiple of 600
        var wh: Double
        var s: Double         // seconds actually counted in it
    }

    static let slotSeconds: Int64 = 600
    static let keptSeconds: Int64 = 7 * 24 * 3600
    /// A gap longer than this between two readings (sleep, the app closed) counts as one ordinary
    /// reading, so a sleeping Mac is never billed at full power.
    static let longestGap: TimeInterval = 150

    var bootAt: Int64 = 0
    var bootWh = 0.0
    var bootPeakW = 0.0
    var bootSeconds = 0.0
    var day = ""
    var dayWh = 0.0
    var month = ""
    var monthWh = 0.0
    var slots: [Slot] = []

    /// The previous reading (not saved: a restart starts counting afresh).
    private var last: Date?
    private enum CodingKeys: String, CodingKey { case bootAt, bootWh, bootPeakW, bootSeconds, day, dayWh, month, monthWh, slots }

    private static let dayFormat: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX"); return f }()
    private static let monthFormat: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM"; f.locale = Locale(identifier: "en_US_POSIX"); return f }()

    /// Counts `watts` for the time since the previous reading (`interval` when there's no usable one).
    mutating func add(watts: Double, now: Date, boot: Date, interval: TimeInterval) {
        guard watts.isFinite, watts > 0, watts <= AppPowerTracker.maxPlausibleWatts else { return }
        var dt = interval
        if let last {
            let gap = now.timeIntervalSince(last)
            if gap > 0 && gap <= Self.longestGap { dt = gap }
        }
        last = now

        let b = Int64(boot.timeIntervalSince1970)
        if bootAt == 0 || abs(b - bootAt) > 120 {
            bootAt = b; bootWh = 0; bootPeakW = 0; bootSeconds = 0
        }
        let today = Self.dayFormat.string(from: now), thisMonth = Self.monthFormat.string(from: now)
        if day != today { day = today; dayWh = 0 }
        if month != thisMonth { month = thisMonth; monthWh = 0 }

        let wh = watts * dt / 3600
        bootWh += wh
        bootSeconds += dt
        dayWh += wh
        monthWh += wh
        bootPeakW = max(bootPeakW, watts)

        let start = Int64(now.timeIntervalSince1970) / Self.slotSeconds * Self.slotSeconds
        if slots.last?.t != start { slots.append(Slot(t: start, wh: 0, s: 0)) }
        slots[slots.count - 1].wh += wh
        slots[slots.count - 1].s += dt
        let cutoff = Int64(now.timeIntervalSince1970) - Self.keptSeconds
        slots.removeAll { $0.t < cutoff }
    }

    /// Energy used in the last `seconds`, and how many of those seconds were counted. A slot that
    /// straddles the start of the stretch counts for the part of it inside, so "the last hour" is
    /// the last 60 minutes, not the last few whole slots.
    func used(lastSeconds seconds: Int64, now: Date) -> (wh: Double, seconds: Double) {
        let end = now.timeIntervalSince1970
        let from = end - Double(seconds)
        let length = Double(Self.slotSeconds)
        var wh = 0.0, counted = 0.0
        for slot in slots {
            let start = Double(slot.t)
            guard start <= end, start + length > from else { continue }
            // The slot being filled right now only reaches as far as now (at least a second).
            let slotEnd = min(start + length, max(end, start + 1))
            let whole = slotEnd - start
            let inside = slotEnd - max(start, from)
            let share = max(0, min(1, inside / whole))
            wh += slot.wh * share
            counted += slot.s * share
        }
        return (wh, counted)
    }

    /// The last 24 hours as 144 ten-minute averages in watts (nil where the Mac was off, asleep or
    /// Batrón wasn't running), oldest first.
    func spark(now: Date) -> [Double?] {
        let count = 144
        let first = Int64(now.timeIntervalSince1970) / Self.slotSeconds * Self.slotSeconds - Int64(count - 1) * Self.slotSeconds
        var out = [Double?](repeating: nil, count: count)
        for slot in slots where slot.s >= 1 {
            let i = Int((slot.t - first) / Self.slotSeconds)
            if i >= 0 && i < count { out[i] = slot.wh * 3600 / slot.s }
        }
        return out
    }

    func summary(now: Date, boot: Date) -> EnergySummary {
        let sameBoot = abs(Int64(boot.timeIntervalSince1970) - bootAt) <= 120
        let hour = used(lastSeconds: 3600, now: now)
        let day = used(lastSeconds: 24 * 3600, now: now)
        let week = used(lastSeconds: Self.keptSeconds, now: now)
        return EnergySummary(
            uptime: now.timeIntervalSince(boot),
            bootWh: sameBoot ? bootWh : 0, bootSeconds: sameBoot ? bootSeconds : 0, bootPeakW: sameBoot ? bootPeakW : 0,
            hourWh: hour.wh, hourSeconds: hour.seconds,
            dayWh: day.wh, daySeconds: day.seconds, weekWh: week.wh, weekSeconds: week.seconds,
            firstSlot: slots.first.map { Date(timeIntervalSince1970: TimeInterval($0.t)) },
            spark: spark(now: now))
    }
}

/// What the panel shows.
struct EnergySummary: Equatable {
    var uptime: TimeInterval = 0
    var bootWh = 0.0, bootSeconds = 0.0, bootPeakW = 0.0
    var hourWh = 0.0, hourSeconds = 0.0
    var dayWh = 0.0, daySeconds = 0.0
    var weekWh = 0.0, weekSeconds = 0.0
    /// The oldest reading kept: "last 7 days" covers less than a week until a week has passed.
    var firstSlot: Date?
    var spark: [Double?] = []

    var available: Bool { bootSeconds > 0 || weekSeconds > 0 }
    var bootAverageW: Double? { bootSeconds >= 60 ? bootWh * 3600 / bootSeconds : nil }

    static func energyText(_ wh: Double) -> String {
        let parts = energyParts(wh)
        return parts.number + " " + parts.unit
    }

    /// The figure and its unit apart, for showing the number big and the unit small.
    static func energyParts(_ wh: Double) -> (number: String, unit: String) {
        if wh >= 1000 { return (String(format: "%.2f", wh / 1000), "kWh") }
        if wh >= 100 { return ("\(Int(wh.rounded()))", "Wh") }
        if wh >= 10 { return (String(format: "%.1f", wh), "Wh") }
        return (String(format: "%.2f", wh), "Wh")
    }

    static func durationText(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        let days = minutes / 1440, hours = minutes / 60 % 24, mins = minutes % 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(mins)m" }
        return "\(mins)m"
    }
}

/// Loads, keeps and saves the log for the app (on the power sampler's queue's callers: the main thread).
final class EnergyStore {
    private(set) var log = EnergyLog()
    private let url: URL?
    private var savedAt = Date.distantPast
    /// Previews and self-tests read the real log but never write to it (the running app owns it).
    private let readOnly = CommandLine.arguments.contains { $0 == "--render-preview" || $0 == "--selftest-power" }

    init(url: URL? = EnergyStore.defaultURL) {
        self.url = url
        if let url, let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode(EnergyLog.self, from: data) {
            log = saved
        }
    }

    static var defaultURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Batron", isDirectory: true).appendingPathComponent("energy.json")
    }

    func add(watts: Double, now: Date, interval: TimeInterval) {
        log.add(watts: watts, now: now, boot: Self.bootTime, interval: interval)
        if now.timeIntervalSince(savedAt) >= 60 { save(); savedAt = now }
    }

    func summary(now: Date = Date()) -> EnergySummary { log.summary(now: now, boot: Self.bootTime) }

    func save() {
        guard !readOnly, let url, let data = try? JSONEncoder().encode(log) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// When the Mac started up (kern.boottime).
    static var bootTime: Date {
        var time = timeval()
        var size = MemoryLayout<timeval>.size
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &time, &size, nil, 0) == 0, time.tv_sec > 0 else {
            return Date().addingTimeInterval(-ProcessInfo.processInfo.systemUptime)
        }
        return Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_usec) / 1e6)
    }
}
