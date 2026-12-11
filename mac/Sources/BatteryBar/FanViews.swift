import FanCore
import SwiftUI

/// The fan button in the header, left of Edit. On automatic: just the fan. Held by Batron: filled,
/// with what it's held to. A click shows or hides the fan card.
struct FanButton: View {
    @ObservedObject var fans: FanController
    let open: Bool
    let action: () -> Void

    private var label: String? {
        switch fans.choice {
        case .auto: return nil
        case .constant: return "\(Int((fans.rpm / 50).rounded() * 50))"
        case .sensor: return fans.temperatures[fans.sensor].map { "\(Int($0.rounded()))\(fans.sensor == .power ? " W" : "°")" } ?? "Sensor"
        case .fullBlast: return "Max"
        }
    }

    var body: some View {
        let on = fans.choice != .auto
        Button(action: action) {
            HStack(spacing: 4) {
                if fans.isBusy {
                    ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 12, height: 12)
                } else {
                    Image(systemName: "fan.fill").font(.system(size: 11.5, weight: .semibold))
                }
                if let label, !fans.isBusy {
                    Text(label).font(.system(size: 11.5, weight: .semibold)).monospacedDigit()
                }
            }
            .foregroundColor(on ? Theme.background : Theme.textSecondary)
            .padding(.horizontal, on ? 9 : 0)
            .frame(minWidth: 26, minHeight: 26)
            .background(Capsule().fill(on ? Theme.textPrimary : Theme.card))
            .overlay(Capsule().strokeBorder(open && !on ? Theme.textSecondary.opacity(0.5) : .clear, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(on ? "Batrón is running the fans. Click to change or go back to automatic" : "Fans: speed and control")
    }
}

/// What the fans are doing, and the choice of how to run them: automatic, one constant speed,
/// following a temperature sensor, or full blast.
struct FanCard: View {
    @ObservedObject var fans: FanController

    private var speeds: String {
        fans.fans.isEmpty ? "—" : fans.fans.map { "\(Int(($0.rpm / 10).rounded() * 10))" }.joined(separator: " · ") + " rpm"
    }

    private var temperatures: String {
        [FanSensor.enclosure, fans.sensor == .power ? .power : .processor].compactMap { sensor in
            fans.temperatures[sensor].map { sensor == .power ? "\(Int($0.rounded())) W" : "\(Self.short(sensor)) \(Int($0.rounded()))°" }
        }.joined(separator: " · ")
    }

    private static func short(_ sensor: FanSensor) -> String {
        switch sensor {
        case .enclosure: return "Case"
        case .power: return "Power"
        case .processor: return "CPU"
        case .graphics: return "GPU"
        case .battery: return "Battery"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(fans.choice != .auto ? Theme.textPrimary : Theme.glyphBackground)
                    Image(systemName: "fan.fill")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(fans.choice != .auto ? Theme.background : Theme.textPrimary)
                }
                .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(fans.fans.count == 1 ? "Fan" : "Fans")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(Theme.textPrimary)
                    // Never cut short: a processor at 100° and over is exactly when it matters.
                    Text(temperatures.isEmpty ? "No temperature sensors" : temperatures)
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundColor(Theme.textSecondary)
                        .lineLimit(1)
                        .fixedSize()
                }
                .layoutPriority(1)
                Spacer(minLength: 6)
                // The speeds give way instead (a little smaller) when both lines are at their widest.
                Text(speeds)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(Theme.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            chips(FanController.Choice.allCases, title: \.title, selected: { fans.choice == $0 }) { fans.select($0) }

            if fans.choice == .constant { constantControls }
            if fans.choice == .sensor { sensorControls }

            if let other = fans.otherFanApp {
                note("\(other) is also running. Two fan apps undo each other: set it to automatic or quit it.")
            } else if fans.heldByOther {
                note("Another program is holding the fans right now.")
            }
            if let error = fans.error {
                Text(error).font(.system(size: 11)).foregroundColor(Theme.low)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(fans.choice != .auto ? Theme.textPrimary.opacity(0.25) : Theme.cardBorder, lineWidth: 1))
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10.5))
            .foregroundColor(Theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func chips<Item: Identifiable>(_ items: [Item], title: KeyPath<Item, String>, selected: @escaping (Item) -> Bool,
                                           action: @escaping (Item) -> Void) -> some View {
        HStack(spacing: 6) {
            ForEach(items) { item in
                let on = selected(item)
                Button { action(item) } label: {
                    Text(item[keyPath: title])
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(on ? Theme.background : Theme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(on ? Theme.textPrimary : Theme.glyphBackground))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// One speed for every fan (each keeps to its own limits). Sent as the slider moves.
    private var constantControls: some View {
        HStack(spacing: 10) {
            Slider(value: $fans.rpm, in: fans.rpmRange, step: 50) { editing in
                if !editing { fans.settingsChanged() }
            }
            .onChange(of: fans.rpm) { _ in fans.settingsChanged() }
            .controlSize(.small)
            .tint(Theme.textPrimary)
            Text(verbatim: "\(Int(fans.rpm.rounded())) rpm")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundColor(Theme.textPrimary)
                .frame(width: 66, alignment: .trailing)
        }
    }

    /// Which sensor to follow, where the fans start speeding up, and where they reach full speed.
    private var sensorControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            chips(fans.sensors, title: \.chip, selected: { fans.sensor == $0 }) { fans.follow($0) }
            degreeRow("Speeds up from", value: $fans.startDegrees, range: fans.sensor.startRange)
            degreeRow("Full speed at", value: $fans.fullDegrees, range: fans.sensor.fullRange)
            // The same two numbers, without thinking in degrees: each click moves both by 2°.
            HStack(spacing: 6) {
                nudgeButton("Too hot", symbol: "flame", help: "Cool more: the fans come in 2° earlier", cooler: true)
                nudgeButton("Too noisy", symbol: "speaker.wave.2", help: "Quieter: the fans come in 2° later", cooler: false)
            }
        }
    }

    private func nudgeButton(_ title: String, symbol: String, help: String, cooler: Bool) -> some View {
        let enabled = fans.canNudge(cooler: cooler)
        return Button { fans.nudge(cooler: cooler) } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 10.5, weight: .semibold))
                Text(title).font(.system(size: 12, weight: .semibold))
            }
            .foregroundColor(enabled ? Theme.textPrimary : Theme.textSecondary.opacity(0.5))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.glyphBackground))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(help)
    }

    private func degreeRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12))
                .foregroundColor(Theme.textSecondary)
            Spacer()
            stepButton("minus") { value.wrappedValue = max(range.lowerBound, value.wrappedValue - 5); fans.settingsChanged() }
            Text(verbatim: "\(Int(value.wrappedValue.rounded()))\(fans.sensor == .power ? " W" : "°C")")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundColor(Theme.textPrimary)
                .frame(width: 44)
            stepButton("plus") { value.wrappedValue = min(range.upperBound, value.wrappedValue + 5); fans.settingsChanged() }
        }
    }

    private func stepButton(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(Theme.textPrimary)
                .frame(width: 24, height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Theme.glyphBackground))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
