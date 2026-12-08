import Foundation
import SwiftUI

/// The built-in keyboard's backlight, set the way the brightness keys and Control Center set it:
/// through macOS's own brightness service (CoreBrightness). No password: any app may change it.
///
/// One button cycles it: off, the lowest step, full. macOS's own settings still apply on top: the
/// light goes out after the idle time set in System Settings, and comes back with the next key press.
@MainActor
final class KeyboardLight: ObservableObject {
    enum Level: Equatable {
        case off, low, high
        /// Set some other way (the brightness keys, Control Center, macOS's automatic adjustment).
        case other

        var next: Level {
            switch self {
            case .off: return .low
            case .low: return .high
            case .high, .other: return .off
            }
        }

        /// The value macOS takes, 0 to 1. The keys move in sixteenths; the lowest is one of them.
        var brightness: Float {
            switch self {
            case .off, .other: return 0
            case .low: return KeyboardLight.lowest
            case .high: return 1
            }
        }

        var title: String {
            switch self {
            case .off: return "off"
            case .low: return "lowest"
            case .high: return "brightest"
            case .other: return "custom"
            }
        }
    }

    nonisolated static let lowest: Float = 1.0 / 16

    /// False on a Mac without a lit built-in keyboard (a Mac mini, a Mac Studio): then no button.
    let available: Bool
    @Published private(set) var level: Level = .off

    private let service: KeyboardBrightnessService?
    private let queue = DispatchQueue(label: "batron.keyboard-light", qos: .userInitiated)
    private var previewing = false

    init() {
        service = KeyboardBrightnessService()
        available = service != nil
    }

    /// Read what it's at now (it may have been changed with the keys since).
    func refresh() {
        guard let service, !previewing else { return }
        queue.async {
            let value = service.brightness()
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.previewing, let value else { return }
                let level = Self.level(for: value)
                if self.level != level { self.level = level }
            }
        }
    }

    /// Off → lowest → brightest → off. A level set some other way goes to off.
    func cycle() {
        guard let service, !previewing else { return }
        let wanted = level.next
        level = wanted   // show it at once; the light follows within a frame
        queue.async {
            _ = service.setBrightness(wanted.brightness)
            let value = service.brightness()
            DispatchQueue.main.async { [weak self] in
                guard let self, let value, self.level == wanted else { return }
                let level = Self.level(for: value)
                if self.level != level { self.level = level }
            }
        }
    }

    /// For rendered previews only: looks set, without touching the keyboard.
    func preview(_ value: Level) {
        previewing = true
        level = value
    }

    nonisolated static func level(for brightness: Float) -> Level {
        if brightness < 0.01 { return .off }
        if abs(brightness - lowest) < 0.02 { return .low }
        if brightness > 0.99 { return .high }
        return .other
    }
}

/// The few calls of macOS's private `KeyboardBrightnessClient` that Batron uses. Looked up at run
/// time and checked one by one, so a macOS that changes them just means no button, never a crash.
@objc private protocol KeyboardBrightnessClientCalls {
    func copyKeyboardBacklightIDs() -> [NSNumber]?
    func isKeyboardBuiltIn(_ keyboard: UInt64) -> Bool
    func brightnessForKeyboard(_ keyboard: UInt64) -> Float
    func setBrightness(_ brightness: Float, fadeSpeed: Int32, commit: Bool, forKeyboard keyboard: UInt64) -> Bool
}

private final class KeyboardBrightnessService: @unchecked Sendable {
    private let client: KeyboardBrightnessClientCalls
    private let keyboard: UInt64
    private let lock = NSLock()

    init?() {
        guard Bundle(path: "/System/Library/PrivateFrameworks/CoreBrightness.framework")?.load() == true,
              let type = NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type else { return nil }
        let object = type.init()
        let needed = ["copyKeyboardBacklightIDs", "isKeyboardBuiltIn:", "brightnessForKeyboard:",
                      "setBrightness:fadeSpeed:commit:forKeyboard:"]
        guard needed.allSatisfy({ object.responds(to: NSSelectorFromString($0)) }) else { return nil }
        let client = unsafeBitCast(object, to: KeyboardBrightnessClientCalls.self)
        let ids = (client.copyKeyboardBacklightIDs() ?? []).map(\.uint64Value)
        // The Mac's own keyboard; an external one with its own light isn't what the button means.
        guard let keyboard = ids.first(where: { client.isKeyboardBuiltIn($0) }) else { return nil }
        self.client = client
        self.keyboard = keyboard
    }

    func brightness() -> Float? {
        lock.lock(); defer { lock.unlock() }
        let value = client.brightnessForKeyboard(keyboard)
        return value.isFinite ? min(1, max(0, value)) : nil
    }

    func setBrightness(_ value: Float) -> Bool {
        lock.lock(); defer { lock.unlock() }
        // A short fade, like the keys; "commit" makes it the level macOS remembers.
        return client.setBrightness(min(1, max(0, value)), fadeSpeed: 0, commit: true, forKeyboard: keyboard)
    }
}

/// The keyboard light button in the header, next to the fan. One click moves to the next level.
/// The glyph is the one macOS uses for keyboard brightness (the brightness keys, Control Center):
/// rays rising over a line. Its circle lights up like the backlight does: dark when off, dimly lit
/// at the lowest step, bright at full.
struct KeyboardLightButton: View {
    @ObservedObject var light: KeyboardLight

    private var fill: Color {
        switch light.level {
        case .off: return Theme.card
        case .low, .other: return Theme.textPrimary.opacity(0.42)
        case .high: return Theme.textPrimary
        }
    }

    var body: some View {
        Button { light.cycle() } label: {
            Image(systemName: "light.max")
                .font(.system(size: 13, weight: .semibold))
                .offset(y: -0.5)   // the glyph's weight sits low: centre it by eye
                .foregroundColor(light.level == .off ? Theme.textSecondary : Theme.background)
                .frame(width: 26, height: 26)
                .background(Circle().fill(fill))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Keyboard light: \(light.level.title). Click for \(light.level.next.title)")
    }
}
