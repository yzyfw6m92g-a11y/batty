import Foundation

/// What the chip itself says it has used, in joules since the Mac started.
///
/// Per-app energy (proc_pid_rusage) only covers processor time of processes macOS lets Batron see:
/// about a third of the Mac's processes (system services run as other users) are invisible to it, and
/// graphics and memory belong to no process at all. The chip's own energy counters cover all of it.
struct ChipEnergy: Equatable {
    var cpu: Double = 0       // every core, every process, macOS itself
    var gpu: Double = 0
    var neural: Double = 0    // the neural engine
    var memory: Double = 0    // memory chips and their controllers
}

/// Average watts of each part over some stretch of time.
struct ChipWatts: Equatable {
    var cpu: Double
    var gpu: Double
    var neural: Double
    var memory: Double

    /// What the chip's graphics, neural engine and memory use together.
    var graphicsAndMemory: Double { gpu + neural + memory }
    var total: Double { cpu + graphicsAndMemory }
}

enum ChipPart { case cpu, gpu, neural, memory }

/// Reads the chip's energy counters through IOReport, the library powermetrics itself uses. Unlike
/// powermetrics it needs no administrator rights. It isn't a documented interface, so everything
/// here fails soft: no library, no channels, or a surprise gives nil, and Batron carries on without
/// the extra detail.
enum ChipMeter {
    /// Which part a channel of the "Energy Model" group belongs to. The group also holds per-core and
    /// per-cluster channels (already inside the totals) and PCIe ports; those are ignored.
    static func part(ofChannel name: String) -> ChipPart? {
        if name.contains("CPU Energy") { return .cpu }
        if name.contains("GPU Energy") { return .gpu }
        if name.hasPrefix("ANE") && !name.contains("SRAM") { return .neural }
        if name.hasPrefix("DRAM") || name.hasPrefix("AMCC") || name.hasPrefix("DCS") { return .memory }
        return nil
    }

    /// Joules in one unit of a channel's value, from its unit label; nil for one we don't know.
    static func joules(perUnit label: String) -> Double? {
        switch label.trimmingCharacters(in: .whitespaces) {
        case "J": return 1
        case "mJ": return 1e-3
        case "uJ", "µJ": return 1e-6
        case "nJ": return 1e-9
        default: return nil
        }
    }

    /// The counters right now, or nil where the chip doesn't offer them (Intel Macs, or a macOS
    /// that changed the interface).
    static func read() -> ChipEnergy? { session?.read() }

    private nonisolated(unsafe) static let session = Session()

    private final class Session {
        typealias CopyChannels = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFMutableDictionary>?
        typealias CreateSubscription = @convention(c) (CFAllocator?, CFMutableDictionary?,
                                                       UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>?,
                                                       UInt64, CFTypeRef?) -> OpaquePointer?
        typealias CreateSamples = @convention(c) (OpaquePointer?, CFMutableDictionary?, CFTypeRef?) -> Unmanaged<CFDictionary>?
        typealias Iterate = @convention(c) (CFDictionary?, @convention(block) (CFDictionary) -> Int32) -> Void
        typealias GetString = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
        typealias GetInteger = @convention(c) (CFDictionary, Int32) -> Int64

        private let lock = NSLock()
        private let subscription: OpaquePointer
        private let channels: CFMutableDictionary
        private let createSamples: CreateSamples
        private let iterate: Iterate
        private let channelName: GetString
        private let channelUnit: GetString
        private let integerValue: GetInteger

        init?() {
            guard let handle = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW) else { return nil }
            func symbol<T>(_ name: String, _ type: T.Type) -> T? {
                dlsym(handle, name).map { unsafeBitCast($0, to: T.self) }
            }
            guard let copyChannels = symbol("IOReportCopyChannelsInGroup", CopyChannels.self),
                  let createSubscription = symbol("IOReportCreateSubscription", CreateSubscription.self),
                  let createSamples = symbol("IOReportCreateSamples", CreateSamples.self),
                  let iterate = symbol("IOReportIterate", Iterate.self),
                  let channelName = symbol("IOReportChannelGetChannelName", GetString.self),
                  let channelUnit = symbol("IOReportChannelGetUnitLabel", GetString.self),
                  let integerValue = symbol("IOReportSimpleGetIntegerValue", GetInteger.self),
                  let wanted = copyChannels("Energy Model" as CFString, nil, 0, 0, 0)?.takeRetainedValue() else { return nil }
            var subscribed: Unmanaged<CFMutableDictionary>?
            guard let subscription = createSubscription(nil, wanted, &subscribed, 0, nil),
                  let channels = subscribed?.takeRetainedValue() else { return nil }
            self.subscription = subscription
            self.channels = channels
            self.createSamples = createSamples
            self.iterate = iterate
            self.channelName = channelName
            self.channelUnit = channelUnit
            self.integerValue = integerValue
        }

        func read() -> ChipEnergy? {
            lock.lock()
            defer { lock.unlock() }
            guard let snapshot = createSamples(subscription, channels, nil)?.takeRetainedValue() else { return nil }
            var total = ChipEnergy()
            var sawCPU = false
            iterate(snapshot) { channel in
                guard let name = self.channelName(channel)?.takeUnretainedValue() as String?,
                      let part = ChipMeter.part(ofChannel: name),
                      let label = self.channelUnit(channel)?.takeUnretainedValue() as String?,
                      let scale = ChipMeter.joules(perUnit: label) else { return 0 }
                let joules = Double(self.integerValue(channel, 0)) * scale
                guard joules.isFinite, joules >= 0 else { return 0 }
                switch part {
                case .cpu: total.cpu += joules; sawCPU = true
                case .gpu: total.gpu += joules
                case .neural: total.neural += joules
                case .memory: total.memory += joules
                }
                return 0
            }
            return sawCPU ? total : nil
        }
    }
}
