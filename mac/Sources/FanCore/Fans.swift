import Foundation

/// One fan as the controller reports it.
public struct FanInfo: Equatable {
    public let index: Int
    public var rpm: Double
    public var minimum: Double
    public var maximum: Double
    public var target: Double
    /// True when something (Batron, or another fan app) has taken it over from macOS.
    public var forced: Bool

    public init(index: Int, rpm: Double, minimum: Double, maximum: Double, target: Double, forced: Bool) {
        self.index = index; self.rpm = rpm; self.minimum = minimum; self.maximum = maximum
        self.target = target; self.forced = forced
    }
}

/// What a sensor-based fan speed follows: the hottest sensor of one kind.
public enum FanSensor: String, CaseIterable, Identifiable {
    /// The Mac's own surface sensors: what a lap or a palm feels. They move slowly (well under a
    /// degree a second), where the hottest processor core swings 5 or 6 degrees a second at idle.
    case enclosure = "case"
    /// Not a temperature: the watts the Mac's body is turning into heat right now (everything it
    /// draws, less the screen's backlight, which leaves through the lid). Heat shows up here
    /// minutes before the case has warmed, so the fans can get ahead of it.
    case power
    case processor, graphics, battery
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .enclosure: return "Case"
        case .power: return "Power"
        case .processor: return "Processor"
        case .graphics: return "Graphics"
        case .battery: return "Battery"
        }
    }

    /// Whether a controller key is one of this kind's temperature sensors. `siliconKeys` is true when
    /// the Mac has Apple silicon's per-core keys (then Intel's names mean other things).
    func matches(_ key: String, siliconKeys: Bool) -> Bool {
        switch self {
        case .enclosure: return key.hasPrefix("Ts")
        case .power: return false   // read from the power keys, not a list of sensors
        case .processor: return siliconKeys ? key.hasPrefix("Tp") || key.hasPrefix("Te") : key.hasPrefix("TC")
        case .graphics: return siliconKeys ? key.hasPrefix("Tg") : key.hasPrefix("TG")
        case .battery: return key.hasPrefix("TB") && key.hasSuffix("T")
        }
    }
}

public extension FanSensor {
    /// A sensible range to start from: the fans at their slowest below the first, flat out at the second.
    var suggested: (start: Double, full: Double) {
        switch self {
        case .enclosure: return (44, 54)
        case .power: return (10, 55)
        case .processor: return (55, 90)
        case .graphics: return (50, 85)
        case .battery: return (34, 45)
        }
    }

    /// A short name, for a row of five.
    var chip: String {
        switch self {
        case .enclosure: return "Case"
        case .power: return "Power"
        case .processor: return "CPU"
        case .graphics: return "GPU"
        case .battery: return "Battery"
        }
    }

    /// What its readings and its range are counted in.
    var unit: String { self == .power ? "W" : "°C" }

    /// How far "too hot" / "too noisy" move the range.
    var nudge: Double { self == .power ? 5 : 2 }

    /// How long a reading is averaged over. Power jumps around far more than a case warms, and the
    /// heat it makes takes a while to arrive anyway.
    var averagingSeconds: Double { self == .power ? 40 : 15 }

    /// Where the range may start and end.
    var startRange: ClosedRange<Double> { self == .power ? 5...80 : 30...80 }
    var fullRange: ClosedRange<Double> { self == .power ? 20...120 : 45...95 }
}

/// Sensor mode without the noise. A fan that follows a temperature directly changes pitch all the
/// time, which is harder on the ear than any one speed. So the temperature is averaged over a
/// quarter of a minute, the speed moves in a few fixed steps, a step up needs the average to be
/// clearly past it, and a step down also needs the fans to have held their speed for a while.
public struct SteadyCurve {
    /// The fans' speeds: step 0 is the slowest, `steps` the fastest.
    public static let steps = 5
    static let upMargin = 0.6, downMargin = 0.75      // in steps, from the current one
    static let upDwell = 8.0, downDwell = 45.0        // seconds at a speed before leaving it
    static let settling = 12.0                        // at the start it may still find its place

    public let start: Double, full: Double, averagingSeconds: Double
    public private(set) var level: Int?
    public private(set) var average: Double?
    private var began: Double?, lastReading: Double?, lastChange: Double?

    public init(start: Double, full: Double, averagingSeconds: Double = 15) {
        self.start = start; self.full = full; self.averagingSeconds = max(1, averagingSeconds)
    }

    /// Takes a reading (`now` in seconds, any clock that only goes forward) and returns the step to run at.
    public mutating func step(temperature: Double, now: Double) -> Int {
        let elapsed = lastReading.map { max(0, now - $0) } ?? 0
        lastReading = now
        if let average {
            let weight = 1 - exp(-elapsed / averagingSeconds)
            self.average = average + (temperature - average) * weight
        } else {
            average = temperature
            began = now
        }
        let position = FanRules.fraction(temperature: average ?? temperature, start: start, full: full) * Double(Self.steps)
        guard let current = level, let lastChange, let began else {
            // The first reading may be a spike: the settling time below lets it correct itself.
            level = Int(position.rounded())
            lastChange = now
            return level!
        }
        let held = now - lastChange, early = now - began < Self.settling
        var next = current
        if position >= Double(current) + Self.upMargin, held >= Self.upDwell || early || position >= Double(current) + 1.5 {
            next = min(Self.steps, Int(position.rounded()))
        } else if position <= Double(current) - Self.downMargin, held >= Self.downDwell || early {
            next = max(0, Int(position.rounded()))
        }
        if next != current {
            level = next
            self.lastChange = now
        }
        return next
    }

    /// The temperature on the curve that gives a step's speed.
    public func temperature(forStep step: Int) -> Double {
        start + (full - start) * Double(step) / Double(Self.steps)
    }
}

/// The heat guard's memory: the processor's average and the step it has the fans on.
///
/// Up is quick (a hot chip can't wait). Down is one step at a time and comes in two kinds:
///  - the chip is clearly cool (the load has gone): a step every `coolDwell`, so the fans are
///    quiet again within a minute or so;
///  - the chip is only a little cooler (the fans are what is keeping it there): a step is tried
///    only once the average is two steps' worth below, after `downDwell`. If that step is followed
///    by a step straight back up it was one too many, and the next try waits twice as long.
/// Measured on a 16-inch MacBook Pro at 60-75 W: each step of fan speed is worth about 3.5 degrees.
public struct HeatGuard {
    public static let steps = 5
    static let upMargin = 0.6, upDwell = 8.0
    /// How far below a step's own temperature the average must be before stepping down from it, in steps.
    static let downMargin = 2.0
    static let firstDownDwell = 45.0, longestDownDwell = 600.0
    /// A step back up this soon after a careful step down means the lower step couldn't hold.
    static let bounceSeconds = 180.0
    /// This far under the guard's start, the fans are no longer what keeps the chip cool.
    static let coolDegrees = 8.0, coolDwell = 20.0

    public private(set) var level = 0
    public private(set) var average: Double?
    public private(set) var downDwell = HeatGuard.firstDownDwell
    private var lastReading: Double?, lastChange: Double?, lastDown: Double?
    private let startingLevel: Int?

    /// `startingLevel`: the step a guard that ran until a moment ago was on, to carry on from
    /// (a change of fan settings starts a new one, and the fans shouldn't dip while it finds its place).
    public init(startingLevel: Int? = nil) {
        self.startingLevel = startingLevel.map { min(Self.steps, max(0, $0)) }
    }

    public var floor: Double { Double(level) / Double(Self.steps) }

    /// Takes the hottest core's reading and returns the least the fans may do, 0 (no say) to 1 (flat out).
    public mutating func update(processor: Double, now: Double) -> Double {
        let elapsed = lastReading.map { max(0, now - $0) } ?? 0
        lastReading = now
        if let average {
            self.average = average + (processor - average) * (1 - exp(-elapsed / FanRules.guardAveragingSeconds))
        } else {
            average = processor
        }
        let smoothed = average ?? processor
        let degreesPerStep = (FanRules.guardFull - FanRules.guardStart) / Double(Self.steps)
        // Where the average sits on the guard's scale, in steps. Below the start it goes negative.
        let position = (smoothed - FanRules.guardStart) / degreesPerStep
        let wanted = min(Self.steps, max(0, Int(position.rounded())))
        if processor >= FanRules.guardPanic {
            if level != Self.steps { level = Self.steps; lastChange = now }
            return 1
        }
        guard let changed = lastChange else {
            // One reading is all there is, and the hottest core jumps about: don't round it up.
            level = startingLevel ?? min(Self.steps, max(0, Int(position.rounded(.down))))
            lastChange = now
            return floor
        }
        let held = now - changed
        let wantsUp = position >= Double(level) + Self.upMargin
        let cool = smoothed <= FanRules.guardStart - Self.coolDegrees
        if wantsUp && wanted > level && (held >= Self.upDwell || position >= Double(level) + 1.5) {
            if let down = lastDown, now - down < Self.bounceSeconds {
                downDwell = min(Self.longestDownDwell, downDwell * 2)
                lastDown = nil
            }
            level = wanted
            lastChange = now
        } else if level > 0 && cool && held >= Self.coolDwell {
            level -= 1
            lastChange = now
        } else if level > 0 && position <= Double(level) - Self.downMargin && held >= downDwell {
            level -= 1
            lastChange = now
            lastDown = now
        }
        // All the way down: the load has gone, so forget the caution it taught.
        if level == 0 && lastDown == nil { downDwell = Self.firstDownDwell }
        return floor
    }
}

/// How the fans are run.
public enum FanMode: Equatable {
    /// macOS decides.
    case auto
    /// One speed, held. Each fan keeps to its own limits.
    case constant(rpm: Double)
    /// Slowest at `start` degrees and below, fastest at `full` and above, in a straight line between.
    case sensor(FanSensor, start: Double, full: Double)
    /// Every fan at its top speed.
    case fullBlast

    /// The words the root helper takes (and `init(arguments:)` reads back).
    public var arguments: [String] {
        switch self {
        case .auto: return ["auto"]
        case .constant(let rpm): return ["constant", String(Int(rpm.rounded()))]
        case .sensor(let sensor, let start, let full): return ["sensor", sensor.rawValue, String(Int(start.rounded())), String(Int(full.rounded()))]
        case .fullBlast: return ["max"]
        }
    }

    /// Strict: anything unexpected is refused (this runs as root).
    public init?(arguments: [String]) {
        guard let word = arguments.first else { return nil }
        switch (word, arguments.count) {
        case ("auto", 1): self = .auto
        case ("max", 1): self = .fullBlast
        case ("constant", 2):
            guard let rpm = Double(arguments[1]), rpm.isFinite, rpm >= 0, rpm <= 20_000 else { return nil }
            self = .constant(rpm: rpm)
        case ("sensor", 4):
            guard let sensor = FanSensor(rawValue: arguments[1]), let start = Double(arguments[2]), let full = Double(arguments[3]),
                  FanRules.validCurve(sensor, start: start, full: full) else { return nil }
            self = .sensor(sensor, start: start, full: full)
        default: return nil
        }
    }
}

/// The arithmetic, apart from the hardware so it can be tested.
public enum FanRules {
    /// Sensor mode's temperatures must make sense: a real range, not one that would let the Mac cook.
    public static let minimumSpread = 10.0
    /// The heat guard. Whatever speed was asked for, the processor decides the least the fans may do:
    /// nothing extra below `guardStart`, flat out from `guardFull`, in steps between (on an average
    /// of the hottest core, so it doesn't jump about). A quiet setting stays quiet until the chip
    /// really is hot, and then gets the cooling it needs instead of being dropped.
    /// (An earlier version handed the fans back to macOS at 100 degrees. Under a heavy load Apple's
    /// chips sit at 100 by design, so that gave up on every long build or render.)
    public static let guardStart = 95.0
    public static let guardFull = 105.0
    public static let guardAveragingSeconds = 10.0
    /// One reading this high is enough: flat out at once, no averaging.
    public static let guardPanic = 108.0

    /// A speed with the guard's floor applied: never below `floor` (0 to 1) of the fan's own range.
    public static func guarded(_ target: Double, fan: FanInfo, floor: Double) -> Double {
        let low = min(fan.minimum, fan.maximum), high = max(fan.minimum, fan.maximum)
        return max(target, low + (high - low) * min(1, max(0, floor)))
    }

    public static func validCurve(_ sensor: FanSensor, start: Double, full: Double) -> Bool {
        sensor.startRange.contains(start) && sensor.fullRange.contains(full) && full - start >= minimumSpread
    }

    /// 0 (slowest) to 1 (fastest) for a temperature on a curve.
    public static func fraction(temperature: Double, start: Double, full: Double) -> Double {
        guard full > start else { return 1 }
        return min(1, max(0, (temperature - start) / (full - start)))
    }

    /// The speed for one fan, inside its own limits. nil in auto mode (and for sensor mode with no reading:
    /// then the caller should fall back to auto rather than guess).
    public static func target(for mode: FanMode, fan: FanInfo, temperature: Double?) -> Double? {
        let low = min(fan.minimum, fan.maximum), high = max(fan.minimum, fan.maximum)
        switch mode {
        case .auto: return nil
        case .fullBlast: return high
        case .constant(let rpm): return min(high, max(low, rpm))
        case .sensor(_, let start, let full):
            guard let temperature else { return nil }
            return low + (high - low) * fraction(temperature: temperature, start: start, full: full)
        }
    }

    /// A fan that is held and asked for clearly more than its slowest: somebody is making it work.
    /// (Held at its slowest it is only being kept quiet, which is no work at all.)
    public static func working(_ fan: FanInfo) -> Bool {
        let low = min(fan.minimum, fan.maximum), high = max(fan.minimum, fan.maximum)
        return fan.forced && fan.target >= low + (high - low) * 0.05
    }

    /// Sensor mode doesn't chase every flicker: a new speed is only sent when it differs enough.
    public static func worthChanging(from current: Double, to wanted: Double, fan: FanInfo) -> Bool {
        abs(wanted - current) >= max(50, (fan.maximum - fan.minimum) * 0.03)
    }
}

/// The fans and sensors of this Mac.
public final class FanHardware {
    private let smc: SMC
    private var sensorKeys: [FanSensor: [String]] = [:]
    public let fanCount: Int
    /// A file to remember the sensor list in, so the next process doesn't have to look for it again.
    /// Only trusted when root owns it and nobody else can write it.
    public var sensorCache: String?

    /// nil on a Mac with no fans (a MacBook Air) or no readable controller.
    public init?() {
        guard let smc = SMC(), let count = smc.read("FNum")?.number, count >= 1, count <= 8 else { return nil }
        self.smc = smc
        fanCount = Int(count)
    }

    public func fans() -> [FanInfo] {
        (0..<fanCount).compactMap { index in
            guard let rpm = smc.read("F\(index)Ac")?.number,
                  let minimum = smc.read("F\(index)Mn")?.number,
                  let maximum = smc.read("F\(index)Mx")?.number, maximum > minimum, maximum > 0 else { return nil }
            return FanInfo(index: index, rpm: rpm, minimum: minimum, maximum: maximum,
                           target: smc.read("F\(index)Tg")?.number ?? rpm,
                           // 1 is manual. 0 is automatic, and 3 is macOS itself holding the fans off while the
                           // Mac is cool: neither means a program has taken them.
                           forced: smc.read("F\(index)Md")?.number == 1)
        }
    }

    /// The hottest sensor of a kind, in °C; nil when the Mac has none that read sensibly.
    public func temperature(_ sensor: FanSensor) -> Double? {
        if sensor == .power { return bodyWatts() }
        if sensorKeys.isEmpty, let cached = cachedSensorKeys() { sensorKeys = cached }
        if sensorKeys.isEmpty {
            let temperatureKeys = smc.allKeys().filter { $0.hasPrefix("T") }
            let silicon = temperatureKeys.contains { $0.hasPrefix("Tp") }
            for kind in FanSensor.allCases {
                sensorKeys[kind] = temperatureKeys.filter { kind.matches($0, siliconKeys: silicon) }
            }
            saveSensorKeys()
        }
        let readings = (sensorKeys[sensor] ?? []).compactMap { smc.read($0)?.number }.filter { $0 > 5 && $0 < 130 }
        return readings.max()
    }

    /// The watts the Mac's body is turning into heat: all it draws, less the screen's backlight.
    private func bodyWatts() -> Double? {
        guard let total = smc.read("PSTR")?.number, total > 0.5, total < 400 else { return nil }
        let screen = smc.read("PDBR")?.number ?? 0
        return screen > 0 && screen < total ? total - screen : total
    }

    private func cachedSensorKeys() -> [FanSensor: [String]]? {
        guard let path = sensorCache else { return nil }
        var info = stat()
        guard stat(path, &info) == 0, info.st_uid == 0, info.st_mode & 0o022 == 0,
              let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        var found: [FanSensor: [String]] = [:]
        for line in text.split(separator: "\n") {
            let words = line.split(separator: " ").map(String.init)
            guard let name = words.first, let kind = FanSensor(rawValue: name) else { return nil }
            let keys = Array(words.dropFirst())
            guard keys.allSatisfy({ $0.utf8.count == 4 }) else { return nil }
            found[kind] = keys
        }
        // Every kind listed, and at least one sensor among them: otherwise look again.
        guard found.count == FanSensor.allCases.count, found.values.contains(where: { !$0.isEmpty }) else { return nil }
        return found
    }

    private func saveSensorKeys() {
        guard let path = sensorCache, getuid() == 0 else { return }
        let text = FanSensor.allCases.map { ([$0.rawValue] + (sensorKeys[$0] ?? [])).joined(separator: " ") }.joined(separator: "\n") + "\n"
        try? text.write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o644)
    }

    /// Takes a fan over and sets its speed. Needs root. True when the controller took both.
    public func force(_ fan: FanInfo, rpm: Double) -> Bool {
        let wanted = min(max(fan.minimum, fan.maximum), max(min(fan.minimum, fan.maximum), rpm))
        // Some Macs want a test flag raised before they accept manual mode; where the key exists, raise it.
        if smc.read("Ftst") != nil, smc.read("Ftst")?.number != 1 { _ = smc.write("Ftst", number: 1) }
        guard smc.write("F\(fan.index)Md", number: 1) else { return false }
        return smc.write("F\(fan.index)Tg", number: wanted)
    }

    /// Hands every fan back to macOS. Needs root.
    @discardableResult
    public func releaseAll() -> Bool {
        var ok = true
        for index in 0..<fanCount where !smc.write("F\(index)Md", number: 0) { ok = false }
        if smc.read("Ftst") != nil { _ = smc.write("Ftst", number: 0) }
        return ok
    }
}
