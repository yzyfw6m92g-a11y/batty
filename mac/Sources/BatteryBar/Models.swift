import Foundation

enum DeviceKind: String, Codable, Hashable {
    case mac, phone, tablet, headphones, earbuds, keyboard, mouse, trackpad, watch, speaker, controller, other

    var symbol: String {
        switch self {
        case .mac: return "laptopcomputer"
        case .phone: return "iphone"
        case .tablet: return "ipad"
        case .headphones: return "headphones"
        case .earbuds: return "earbuds"
        case .keyboard: return "keyboard"
        case .mouse: return "magicmouse"
        case .trackpad: return "rectangle.and.hand.point.up.left"
        case .watch: return "applewatch"
        case .speaker: return "hifispeaker"
        case .controller: return "gamecontroller"
        case .other: return "dot.radiowaves.left.and.right"
        }
    }

    /// Best guess from a device name plus an optional hint (Bluetooth minor type, accessory category).
    static func guess(name: String, hint: String? = nil) -> DeviceKind {
        let text = (name + " " + (hint ?? "")).lowercased()
        func has(_ words: String...) -> Bool { words.contains { text.contains($0) } }

        if has("buds", "airpods", "earbud", "galaxy buds", "earfun") { return .earbuds }
        if has("headphone", "headset", "wh-", "xm4", "xm5", "xm6", "bose", "beats", "qc", "handsfree") { return .headphones }
        if has("keyboard") { return .keyboard }
        if has("trackpad") { return .trackpad }
        if has("mouse", "mx anywhere", "mx master") { return .mouse }
        if has("watch") { return .watch }
        if has("controller", "dualsense", "xbox", "gamepad") { return .controller }
        if has("speaker", "soundlink", "jbl", "homepod") { return .speaker }
        if has("ipad", "tablet", "tab ") { return .tablet }
        if has("phone", "pixel", "galaxy", "oneplus") { return .phone }
        if has("macbook", "imac", "mac ") { return .mac }
        return .other
    }
}

struct BatteryPart: Hashable, Codable {
    var label: String      // "" for a single battery, otherwise "Left", "Right", "Case"
    var percent: Int
}

struct DeviceBattery: Identifiable, Hashable, Codable {
    var id: String
    var name: String
    var kind: DeviceKind
    var parts: [BatteryPart]
    var isCharging: Bool = false
    var isPluggedIn: Bool = false
    var note: String? = nil
    var updatedAt: Date = Date()
    /// Power through the battery when it was read, in watts (Mac, phones, tablets; nil for
    /// accessories). Charging: going in. Not charging: the drain, what the device is using.
    var watts: Double? = nil

    /// "18 W" while charging, otherwise nil.
    var chargingWatts: String? {
        guard isCharging, let watts, watts > 0 else { return nil }
        return Self.wattsText(watts)
    }

    /// "8.4 W" while running on battery (what the device is using), otherwise nil.
    var drainWattsText: String? {
        guard !isCharging, let watts, watts > 0 else { return nil }
        return Self.wattsText(watts)
    }

    /// Android counts a full battery on the charger as "charging". At 100% with next to nothing
    /// going in it's full, and should say so instead of "Charging".
    static let fullTrickleWatts = 0.5
    static func isFull(charging: Bool, percent: Int, watts: Double?) -> Bool {
        charging && percent >= 100 && (watts ?? 0) < fullTrickleWatts
    }

    static func wattsText(_ watts: Double) -> String {
        watts >= 10 ? "\(Int(watts.rounded())) W" : String(format: "%.1f W", watts)
    }

    /// The number shown big: the single/main battery, or the lower earbud, or the lowest part.
    var primaryPercent: Int? {
        if let main = parts.first(where: { $0.label.isEmpty }) { return main.percent }
        let buds = parts.filter { $0.label == "Left" || $0.label == "Right" }.map(\.percent)
        return buds.min() ?? parts.map(\.percent).min()
    }

    var isLow: Bool { (primaryPercent ?? 100) <= 20 && !isCharging }

    var partsSummary: String? {
        guard parts.count > 1 else { return nil }
        return parts.map { part in
            let short = part.label == "Left" ? "L" : part.label == "Right" ? "R" : part.label
            return short.isEmpty ? "\(part.percent)%" : "\(short) \(part.percent)%"
        }.joined(separator: "  ·  ")
    }

    /// Merges another reading of the same device (from a different source).
    mutating func absorb(_ other: DeviceBattery) {
        for part in other.parts where !parts.contains(where: { $0.label == part.label }) {
            parts.append(part)
        }
        isCharging = isCharging || other.isCharging
        isPluggedIn = isPluggedIn || other.isPluggedIn
        if kind == .other { kind = other.kind }
        if note == nil { note = other.note }
    }
}

// MARK: - Phone reports

/// What the Android app POSTs to the Mac.
struct PhoneReport: Codable {
    struct Accessory: Codable {
        let name: String
        let battery: Int
    }

    let deviceId: String
    let deviceName: String
    /// "phone" or "tablet" (older app versions don't send it).
    let kind: String?
    let battery: Int
    let charging: Bool
    /// Power going into its battery while charging (Batron 1.3.2 and later).
    let watts: Double?
    let accessories: [Accessory]?
    /// The apps using its battery, biggest first (Batron for Android 1.5 and later; absent when
    /// Android hasn't been told to share it).
    let apps: [PhoneApp]?
    /// The one app using a lot right now, if any.
    let heavy: PhoneApp?
}

/// One app's use of a phone's or tablet's battery.
struct PhoneApp: Codable, Hashable {
    let name: String
    /// Share of the whole battery used since the last charge, 0...100.
    let percent: Int
    let mah: Double?
    /// Average draw over the last while, in watts (0 when not yet known).
    let watts: Double?
}

/// The last report received from one phone, persisted across launches.
struct PhoneSnapshot: Identifiable, Codable, Hashable {
    let deviceId: String
    var deviceName: String
    var receivedAt: Date
    var devices: [DeviceBattery]
    /// Optional so snapshots saved by older versions still load.
    var apps: [PhoneApp]? = nil
    var heavy: PhoneApp? = nil

    var id: String { deviceId }

    var isTablet: Bool { devices.first?.kind == .tablet }

    /// Reports normally arrive every ~15 minutes; past this it is shown as stale.
    var isStale: Bool { Date().timeIntervalSince(receivedAt) > 40 * 60 }

    private static let storageKey = "phones.v1"

    static func loadAll() -> [PhoneSnapshot] {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              var phones = try? JSONDecoder().decode([PhoneSnapshot].self, from: data) else { return [] }
        // Saved before "full" was told apart from "charging": apply the same rule as a new report.
        for p in phones.indices {
            for d in phones[p].devices.indices {
                let device = phones[p].devices[d]
                guard device.kind == .phone || device.kind == .tablet,
                      DeviceBattery.isFull(charging: device.isCharging, percent: device.primaryPercent ?? 0, watts: device.watts) else { continue }
                phones[p].devices[d].isCharging = false
                phones[p].devices[d].isPluggedIn = true
                phones[p].devices[d].note = "Fully charged"
                phones[p].devices[d].watts = nil
            }
        }
        return phones
    }

    static func saveAll(_ phones: [PhoneSnapshot]) {
        if let data = try? JSONEncoder().encode(phones) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }
}

/// An Android build on offer: phones with a lower versionCode download /apk, check its size and
/// SHA-256, and install it.
struct WireAndroid: Codable {
    let versionCode: Int
    let versionName: String
    let sha256: String
    let size: Int
}

/// What the Mac sends back to the phone, so the phone can show the Mac's batteries too.
struct WireDevice: Codable {
    let name: String
    let kind: String
    let percent: Int
    let charging: Bool
    let detail: String?
    /// Watts going into its battery while charging, or the drain while it runs on battery.
    var watts: Double? = nil
}

/// The Mac's own power picture, for the phone's screen.
struct WireApp: Codable {
    let name: String
    let watts: Double
    /// Graphics-chip busy share, percent (nil when negligible).
    var gpu: Int? = nil
}

struct WireHeavy: Codable {
    let name: String
    let watts: Double
    var gpu: Int? = nil
    /// Share of the Mac's drain, percent (on battery).
    var share: Int? = nil
    let onBattery: Bool
}

struct WirePower: Codable {
    var systemWatts: Double? = nil
    var onBattery: Bool
    var apps: [WireApp] = []
    var heavy: WireHeavy? = nil
}

struct WireStatus: Codable {
    let macName: String
    let updatedAt: Double
    let devices: [WireDevice]
    /// Where phones can reach this Mac off the home Wi‑Fi (nil when Tailscale is off).
    let tailscaleIP: String?
    let tailscaleName: String?
    /// Internet route through Tailscale Funnel (works with Tailscale off on the phone), and its secret.
    var remoteURL: String? = nil
    var remoteToken: String? = nil
    /// Every phone/tablet's last report, so each one can show the others (widget, app).
    var phones: [WirePhone] = []
    /// Names and order picked in the panel, for the desktop widget. Phones keep their own.
    var labels: [String: String]? = nil
    var orders: [String: [String]]? = nil
    /// Keys the panel hides (the desktop widget leaves them out too).
    var hidden: [String]? = nil
    /// The newest Android build this Mac offers (GET /apk), so phones can update themselves.
    var android: WireAndroid? = nil
    /// Which apps are using the Mac's power right now.
    var power: WirePower? = nil
    /// How soon the desktop widget should ask again (it also reloads when told). Longer only when
    /// the Mac is nearly out of battery.
    var widgetRefreshSeconds: Int? = nil
}

struct WirePhone: Codable {
    let deviceId: String
    let updatedAt: Double
    let devices: [WireDevice]
}

enum TimeText {
    static func ago(_ date: Date, now: Date = Date()) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(seconds / 60)m ago" }
        if seconds < 86_400 { return "\(seconds / 3600)h ago" }
        return "\(seconds / 86_400)d ago"
    }

    static func clock(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }

    static func duration(minutes: Int) -> String {
        let h = minutes / 60, m = minutes % 60
        return h > 0 ? "\(h)h \(m)m" : "\(m)m"
    }
}
