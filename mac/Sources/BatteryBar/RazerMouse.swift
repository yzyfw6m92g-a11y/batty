import Foundation
import IOKit
import IOKit.hid

/// The Razer Viper V3 Pro's battery, read straight from the mouse over HID (no Synapse), the same
/// OpenRazer protocol as the Windows app: a 90-byte feature report, command class 0x07, id 0x80
/// for the level (0-255) and 0x84 for charging.
///
/// On this MacBook the mouse is only used at the desk, so it is shown only while the CalDigit
/// Thunderbolt dock is connected. Away from the dock it would be a stale, pointless row.
enum RazerMouse {
    private static let vendor = 0x1532
    private static let mice: [(pid: Int, name: String)] = [(0x00C1, "Razer Viper V3 Pro"), (0x00C0, "Razer Viper V3 Pro")]
    private static let transactionIDs: [UInt8] = [0x1F, 0xFF, 0x3F, 0x9F]
    private static let keepLast: TimeInterval = 30 * 60

    private static let lock = NSLock()
    private static var last: DeviceBattery?
    private static var lastAt = Date.distantPast
    private static var workingTID: UInt8?

    /// The mouse's battery, or nil away from the dock / when it's not there or doesn't answer.
    static func device() -> DeviceBattery? {
        guard Dock.calDigitConnected() else {
            lock.lock(); last = nil; lock.unlock()
            return nil
        }
        lock.lock(); defer { lock.unlock() }
        if let reading = read() {
            last = reading
            lastAt = Date()
            return reading
        }
        // A sleeping mouse keeps its last reading for a while, then drops off.
        if let last, Date().timeIntervalSince(lastAt) < keepLast { return last }
        last = nil
        return nil
    }

    private static func read() -> DeviceBattery? {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatchingMultiple(manager, mice.map {
            [kIOHIDVendorIDKey: vendor, kIOHIDProductIDKey: $0.pid] as CFDictionary
        } as CFArray)
        guard let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else { return nil }
        for hid in set {
            let pid = IOHIDDeviceGetProperty(hid, kIOHIDProductIDKey as CFString) as? Int ?? 0
            guard let name = mice.first(where: { $0.pid == pid })?.name else { continue }
            for tid in workingTID.map({ [$0] + transactionIDs }) ?? transactionIDs {
                guard let level = query(hid, tid: tid, command: 0x80) else { continue }
                workingTID = tid
                let charging = query(hid, tid: tid, command: 0x84) == 1
                let percent = min(100, Int((Double(level) * 100 / 255).rounded()))
                return DeviceBattery(id: "razer:viper", name: name, kind: .mouse,
                                     parts: [BatteryPart(label: "", percent: percent)], isCharging: charging)
            }
        }
        return nil
    }

    /// Sends one command (class 0x07) and returns argument[1] of the answer.
    private static func query(_ hid: IOHIDDevice, tid: UInt8, command: UInt8) -> UInt8? {
        var request = [UInt8](repeating: 0, count: 90)
        request[1] = tid
        request[5] = 0x02   // data size
        request[6] = 0x07   // command class
        request[7] = command
        var crc: UInt8 = 0
        for i in 2...87 { crc ^= request[i] }
        request[88] = crc
        guard IOHIDDeviceSetReport(hid, kIOHIDReportTypeFeature, 0, request, request.count) == kIOReturnSuccess else { return nil }
        Thread.sleep(forTimeInterval: 0.04)
        for _ in 0..<8 {
            var answer = [UInt8](repeating: 0, count: 90)
            var length = answer.count
            guard IOHIDDeviceGetReport(hid, kIOHIDReportTypeFeature, 0, &answer, &length) == kIOReturnSuccess,
                  length >= 10 else { return nil }
            switch answer[0] {
            case 0x02: return answer[6] == 0x07 && answer[7] == command ? answer[9] : nil
            case 0x01: Thread.sleep(forTimeInterval: 0.06)   // busy
            default: return nil                               // failed, asleep or not supported
            }
        }
        return nil
    }
}

/// The CalDigit Thunderbolt dock: its Thunderbolt switch names CalDigit as vendor, and its USB
/// hubs and controllers use CalDigit's USB vendor id (0x2188).
enum Dock {
    static func calDigitConnected() -> Bool {
        if anyService("IOThunderboltSwitch", where: { props in
            ["Device Vendor Name", "Vendor Name"].contains { (props[$0] as? String)?.localizedCaseInsensitiveContains("caldigit") == true }
        }) { return true }
        return anyService("IOUSBHostDevice", where: { props in
            props["idVendor"] as? Int == 0x2188
                || (props["USB Vendor Name"] as? String)?.localizedCaseInsensitiveContains("caldigit") == true
        })
    }

    private static func anyService(_ className: String, where test: ([String: Any]) -> Bool) -> Bool {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(iterator) }
        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            defer { IOObjectRelease(entry) }
            var props: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(entry, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let dict = props?.takeRetainedValue() as? [String: Any], test(dict) { return true }
            entry = IOIteratorNext(iterator)
        }
        return false
    }
}
