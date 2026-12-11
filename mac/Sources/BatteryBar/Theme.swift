import SwiftUI

/// Matte black, high-contrast. Color is only used for meaning: red = low, green = charging.
enum Theme {
    static let background = Color(hex: 0x0A0A0B)
    static let card = Color(hex: 0x151516)
    static let cardBorder = Color.white.opacity(0.06)
    static let glyphBackground = Color(hex: 0x222224)
    static let track = Color.white.opacity(0.09)

    static let textPrimary = Color(hex: 0xF4F4F0)      // warm off-white, the numbers
    static let textSecondary = Color(hex: 0x8E8E93)
    static let textTertiary = Color(hex: 0x6B6B70)      // the quietest text: still readable at 10.5 pt

    static let low = Color(hex: 0xFF453A)
    static let charging = Color(hex: 0x32D74B)
    static let stale = Color(hex: 0xFFD60A)
    static let lowPower = Color(hex: 0xFFD60A)            // same yellow macOS/iOS use
    static let cardHover = Color(hex: 0x1B1B1D)
    /// A full battery: crisp sky blue while it sits on the charger, deep blue once it's off it.
    static let fullOnCharger = Color(hex: 0x6AD0FF)
    static let fullOnBattery = Color(hex: 0x2459C8)

    static func barColor(for device: DeviceBattery) -> Color {
        if (device.primaryPercent ?? 0) >= 100 { return device.isCharging || device.isPluggedIn ? fullOnCharger : fullOnBattery }
        if device.isCharging { return charging }
        if device.isLow { return low }
        return textPrimary
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}
