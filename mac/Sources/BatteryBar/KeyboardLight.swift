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
/// A keyboard with three small rays above it, on the same dark circle as the other header buttons.
/// Only the pieces light up, like the backlight itself: all dim when off; the keyboard lit at the
/// lowest step; the keyboard and the rays lit at full.
struct KeyboardLightButton: View {
    @ObservedObject var light: KeyboardLight

    private var keyboardColor: Color { light.level == .off ? Theme.textSecondary : Theme.textPrimary }
    private var raysColor: Color {
        switch light.level {
        case .off: return Theme.textSecondary.opacity(0.6)
        case .low: return Theme.textSecondary
        case .high, .other: return Theme.textPrimary
        }
    }

    var body: some View {
        Button { light.cycle() } label: {
            ZStack {
                Circle().fill(Theme.card)
                VStack(spacing: 1.5) {
                    KeyboardRays()
                        .stroke(raysColor, style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                        .frame(width: 11, height: 4)
                    Image(systemName: "keyboard")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(keyboardColor)
                }
                .offset(y: 0.5)
            }
            .frame(width: 26, height: 26)
            .contentShape(Circle())
            .animation(.easeOut(duration: 0.15), value: light.level)
        }
        .buttonStyle(.plain)
        .help("Keyboard light: \(light.level.title). Click for \(light.level.next.title)")
    }
}

/// Three short rays fanning up from the keyboard: one straight up, one to each side.
private struct KeyboardRays: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let midX = rect.midX
        path.move(to: CGPoint(x: midX, y: rect.maxY))
        path.addLine(to: CGPoint(x: midX, y: rect.minY))
        path.move(to: CGPoint(x: rect.minX + rect.width * 0.18, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + rect.height * 0.25))
        path.move(to: CGPoint(x: rect.maxX - rect.width * 0.18, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + rect.height * 0.25))
        return path
    }
}
