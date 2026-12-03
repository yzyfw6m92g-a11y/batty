import Foundation
import IOKit
import IOKit.ps

/// Battery sources on the Mac itself:
/// - IOPowerSources: the Mac's internal battery, plus Bluetooth accessories that bluetoothd
///   publishes as power sources (this is where headphones like the WH-1000XM5 show up —
///   it's the same data the Bluetooth menu uses).
/// - IORegistry `BatteryPercent*` keys (Magic Mouse/Keyboard/Trackpad, AirPods, …).
/// - `system_profiler SPBluetoothDataType` battery fields.
enum SystemBattery {

    static var macName: String { Host.current().localizedName ?? "This Mac" }

    static func powerSourceDevices() -> [DeviceBattery] {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return [] }

        var found: [DeviceBattery] = []
        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
                  let current = desc[kIOPSCurrentCapacityKey] as? Int,
                  let maxCapacity = desc[kIOPSMaxCapacityKey] as? Int,
                  maxCapacity > 0 else { continue }

            let percent = min(100, max(0, Int((Double(current) / Double(maxCapacity) * 100).rounded())))
            let charging = (desc[kIOPSIsChargingKey] as? Bool) ?? false
            let part = [BatteryPart(label: "", percent: percent)]

            if (desc[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType {
                let pluggedIn = (desc[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
                found.append(DeviceBattery(
                    id: "ps:internal",
                    name: macName,
                    kind: .mac,
                    parts: part,
                    isCharging: charging,
                    isPluggedIn: pluggedIn,
                    note: macNote(desc: desc, percent: percent, charging: charging, pluggedIn: pluggedIn),
                    // Into the battery while charging; out of it (the whole Mac's draw) on battery.
                    watts: charging ? chargingWatts() : (pluggedIn ? nil : drainWatts())
                ))
            } else {
                let name = (desc[kIOPSNameKey] as? String) ?? "Accessory"
                let category = desc["Accessory Category"] as? String
                found.append(DeviceBattery(
                    id: "ps:\(name)",
                    name: name,
                    kind: DeviceKind.guess(name: name, hint: category),
                    parts: part,
                    isCharging: charging
                ))
            }
        }
        return found
    }

    /// The battery's own current × voltage (AppleSmartBattery), when current flows in.
    static func chargingWatts() -> Double? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        func number(_ key: String) -> Int64? {
            (IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber)?.int64Value
        }
        guard let milliamps = number("Amperage"), let millivolts = number("Voltage"),
              milliamps > 0, millivolts > 0 else { return nil }
        let watts = Double(milliamps) * Double(millivolts) / 1_000_000
        return watts > 0.2 && watts < 250 ? watts : nil
    }

    /// What the whole Mac is consuming right now, in watts, while running on battery. The battery
    /// gauge reports it as SystemLoad (refreshed about every 15 s); current × voltage is the fallback.
    static func drainWatts() -> Double? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        if let telemetry = IORegistryEntryCreateCFProperty(service, "PowerTelemetryData" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any],
           let milliwatts = (telemetry["SystemLoad"] as? NSNumber)?.doubleValue {
            let watts = milliwatts / 1000
            if watts > 0.2 && watts < 250 { return watts }
        }
        func number(_ key: String) -> Int64? {
            (IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber)?.int64Value
        }
        guard let milliamps = number("Amperage"), let millivolts = number("Voltage"),
              milliamps < 0, millivolts > 0 else { return nil }
        let watts = Double(-milliamps) * Double(millivolts) / 1_000_000
        return watts > 0.2 && watts < 250 ? watts : nil
    }

    private static func macNote(desc: [String: Any], percent: Int, charging: Bool, pluggedIn: Bool) -> String {
        if charging {
            let minutes = desc[kIOPSTimeToFullChargeKey] as? Int ?? -1
            return minutes > 0 ? "Charging · \(TimeText.duration(minutes: minutes)) to full" : "Charging"
        }
        if pluggedIn {
            return percent >= 100 ? "Fully charged" : "Plugged in · not charging"
        }
        let minutes = desc[kIOPSTimeToEmptyKey] as? Int ?? -1
        return minutes > 0 ? "\(TimeText.duration(minutes: minutes)) remaining" : "On battery"
    }

    // MARK: - IORegistry

    private static let registryKeys: [(key: String, label: String)] = [
        ("BatteryPercent", ""),
        ("BatteryPercentSingle", ""),
        ("BatteryPercentLeft", "Left"),
        ("BatteryPercentRight", "Right"),
        ("BatteryPercentCase", "Case"),
    ]

    static func ioRegistryDevices() -> [DeviceBattery] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOService"), &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }

        var found: [DeviceBattery] = []
        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            var props: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(entry, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let dict = props?.takeRetainedValue() as? [String: Any],
               let device = registryDevice(from: dict) {
                found.append(device)
            }
            IOObjectRelease(entry)
            entry = IOIteratorNext(iterator)
        }
        return found
    }

    private static func registryDevice(from dict: [String: Any]) -> DeviceBattery? {
        let parts: [BatteryPart] = registryKeys.compactMap { item in
            guard let pct = dict[item.key] as? Int, (0...100).contains(pct) else { return nil }
            return BatteryPart(label: item.label, percent: pct)
        }
        guard !parts.isEmpty else { return nil }

        let rawName = (dict["Product"] as? String)
            ?? (dict["DeviceName"] as? String)
            ?? (dict["BluetoothDeviceName"] as? String)
        guard let name = rawName, name != "gas gauge battery" else { return nil }
        return DeviceBattery(id: "io:\(name)", name: name, kind: DeviceKind.guess(name: name), parts: parts)
    }

    // MARK: - system_profiler (connected Bluetooth devices)

    private static let profilerKeys: [(key: String, label: String)] = [
        ("device_batteryLevelMain", ""),
        ("device_batteryLevel", ""),
        ("device_batteryLevelLeft", "Left"),
        ("device_batteryLevelRight", "Right"),
        ("device_batteryLevelCase", "Case"),
    ]

    static func bluetoothProfilerDevices() -> [DeviceBattery] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        process.arguments = ["SPBluetoothDataType", "-json"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let controllers = root["SPBluetoothDataType"] as? [[String: Any]] else { return [] }

        var found: [DeviceBattery] = []
        for controller in controllers {
            guard let connected = controller["device_connected"] as? [[String: [String: Any]]] else { continue }
            for entry in connected {
                for (name, props) in entry {
                    let parts: [BatteryPart] = profilerKeys.compactMap { item in
                        guard let text = props[item.key] as? String,
                              let pct = Int(text.filter(\.isNumber)) else { return nil }
                        return BatteryPart(label: item.label, percent: pct)
                    }
                    guard !parts.isEmpty else { continue }
                    let hint = props["device_minorType"] as? String
                    found.append(DeviceBattery(
                        id: "sp:\(name)",
                        name: name,
                        kind: DeviceKind.guess(name: name, hint: hint),
                        parts: parts
                    ))
                }
            }
        }
        return found
    }
}
