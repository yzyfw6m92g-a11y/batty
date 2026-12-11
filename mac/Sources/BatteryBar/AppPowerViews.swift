import AppKit
import SwiftUI

// MARK: - App icons

@MainActor
enum AppIcons {
    private static var cache: [String: NSImage] = [:]

    static func icon(for path: String?) -> NSImage? {
        guard let path, FileManager.default.fileExists(atPath: path) else { return nil }
        if let cached = cache[path] { return cached }
        let image = NSWorkspace.shared.icon(forFile: path)
        cache[path] = image
        return image
    }
}

/// An app's own icon, or a plain glyph for background processes.
struct AppIconView: View {
    let path: String?
    var size: CGFloat = 26

    var body: some View {
        if let image = AppIcons.icon(for: path) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous).fill(Theme.glyphBackground)
                Image(systemName: path == nil ? "terminal" : "app.fill")
                    .font(.system(size: size * 0.48, weight: .medium))
                    .foregroundColor(Theme.textSecondary)
            }
            .frame(width: size, height: size)
        }
    }
}

// MARK: - The alert on the main screen

/// Shown straight under the Mac's battery whenever one app is using a lot of power: no click needed.
struct HeavyAppCard: View {
    let heavy: HeavyApp
    /// Tapping it opens the full per-app list below.
    let onTap: () -> Void
    @State private var hovering = false

    private var percentBusy: Int? { heavy.gpuBusy.map { Int(($0 * 100).rounded()) } }

    /// The big number: watts, or the graphics chip's busy share when processor watts are small.
    private var big: (value: String, unit: String) {
        if heavy.watts >= 1 || percentBusy == nil {
            let text = DeviceBattery.wattsText(heavy.watts)
            let pieces = text.split(separator: " ")
            return (String(pieces.first ?? ""), "W")
        }
        return ("\(percentBusy ?? 0)", "% GPU")
    }

    private var detail: String {
        var parts: [String] = []
        if heavy.onBattery, let share = heavy.drainShare, share >= 0.05 {
            parts.append("\(Int((share * 100).rounded()))% of your drain")
        }
        if heavy.hitsGPU, let percent = percentBusy {
            parts.append("GPU \(percent)%")
        }
        if parts.isEmpty { parts.append("Using a lot of power") }
        return parts.joined(separator: "  ·  ")
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 5) {
                    Image(systemName: "flame.fill").font(.system(size: 10, weight: .bold))
                    Text(heavy.onBattery ? "HEAVY DRAIN" : "HEAVY USE")
                        .font(.system(size: 10.5, weight: .semibold))
                        .tracking(0.8)
                    Spacer()
                }
                .foregroundColor(Theme.low)

                HStack(spacing: 12) {
                    AppIconView(path: heavy.path, size: 34)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(heavy.name)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(Theme.textPrimary)
                            .lineLimit(1)
                        Text(detail)
                            .font(.system(size: 11))
                            .foregroundColor(Theme.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    HStack(alignment: .firstTextBaseline, spacing: 1) {
                        Text(big.value)
                            .font(.system(size: 26, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundColor(Theme.low)
                        Text(big.unit)
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundColor(Theme.textSecondary)
                    }
                }
            }
            .padding(12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(hovering ? Theme.cardHover : Theme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Theme.low.opacity(0.45), lineWidth: 1)
        )
        .onHover { hovering = $0 }
        .help("Click to see how much power every app is using")
    }
}

// MARK: - The list

struct PowerByAppSection: View {
    let power: AppPowerSnapshot
    @Binding var collapsed: Bool
    /// Called with the new window (seconds; 0 = now) when another one is picked.
    var onWindow: (Int) -> Void = { _ in }
    @AppStorage(AppPowerMonitor.windowKey) private var window = 60

    static func windowTitle(_ seconds: Int) -> String {
        seconds == 0 ? "Now" : seconds < 3600 ? "\(seconds / 60)m" : "\(seconds / 3600)h"
    }

    /// Over how long the figures are averaged: the shortest shows what is happening this moment,
    /// the longest what has really been draining the battery.
    private var windowPicker: some View {
        HStack(spacing: 6) {
            ForEach(AppPowerMonitor.windowChoices, id: \.self) { seconds in
                let selected = window == seconds
                Button {
                    window = seconds
                    onWindow(seconds)
                } label: {
                    Text(Self.windowTitle(seconds))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(selected ? Theme.background : Theme.textSecondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(selected ? Theme.textPrimary : Theme.glyphBackground))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(seconds == 0 ? "What each app is using right now (the last few seconds)"
                                   : "Each app's average over the last \(seconds / 60) minute\(seconds == 60 ? "" : "s")")
            }
        }
    }

    private static let maxRows = 6

    private var listed: [AppEntry] {
        power.apps.filter { $0.watts >= 0.1 || $0.gpuBusy >= 0.15 }
    }

    private var summary: Text? {
        guard let top = listed.first else { return nil }
        return Text("\(top.name.prefix(16)) · \(Self.wattsLabel(top.watts))")
    }

    var body: some View {
        if power.available {
            DeviceSection(title: "Power by app", collapsed: $collapsed, collapsedSummary: summary) {
                card
            }
        }
    }

    private var card: some View {
        let shown = Array(listed.prefix(Self.maxRows))
        let rest = Array(listed.dropFirst(Self.maxRows))
        return VStack(alignment: .leading, spacing: 11) {
            windowPicker
            if shown.isEmpty {
                Text("Nothing is using much power right now")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.textTertiary)
            }
            ForEach(shown) { app in
                AppPowerRow(app: app, subtitle: subtitle(for: app))
            }
            if !rest.isEmpty {
                HStack {
                    Text("\(rest.count) more")
                    Spacer()
                    Text(Self.wattsLabel(rest.reduce(0) { $0 + $1.watts }))
                        .monospacedDigit()
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(Theme.textTertiary)
                .padding(.leading, 36)
            }
            let rows = restRows
            if !rows.isEmpty {
                Divider().overlay(Theme.cardBorder)
                ForEach(rows, id: \.title) { row in
                    PowerRestRow(symbol: row.symbol, title: row.title, subtitle: row.subtitle,
                                 watts: Self.wattsLabel(row.watts))
                }
            }
            Text(footnote)
                .font(.system(size: 10.5))
                .lineSpacing(1.5)
                .foregroundColor(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground()
    }

    /// Where the rest of the Mac's power goes, from the chip's counters and the battery gauge. Each
    /// row appears only when it is a real amount (and known).
    private var restRows: [(symbol: String, title: String, subtitle: String, watts: Double)] {
        var rows: [(symbol: String, title: String, subtitle: String, watts: Double)] = []
        if let background = power.backgroundWatts, background >= 0.1 {
            rows.append(("gearshape", "Other processor use", "System services and overhead", background))
        }
        if let chip = power.graphicsAndMemoryWatts, chip >= 0.1 {
            rows.append(("memorychip", "Graphics & memory", power.appsGraphicsWatts >= 0.1 ? "Memory, and graphics no app accounts for" : "GPU, neural engine and memory", chip))
        }
        if let other = power.everythingElseWatts, other >= 0.5 {
            rows.append(("display", "Screen & everything else",
                         power.chip == nil ? "Display, graphics, system" : "Display, storage and ports",
                         other))
        }
        return rows
    }

    private var footnote: String {
        let covered = Int(power.coveredSeconds.rounded())
        let stretch = covered < 2 ? "second" : covered < 50 ? "\(covered) seconds" : covered < 90 ? "minute" : "\(Int((power.coveredSeconds / 60).rounded())) minutes"
        var text = "Each app's average over the last \(stretch): macOS's estimate of its processor energy"
        if power.appScale > 1.01 { text += ", scaled up toward the chip's own total" }
        text += power.chip != nil ? ", plus its share of the graphics chip's. The screen belongs to no app." : ", without graphics or the screen."
        if power.chip != nil { text += " The rest comes from the chip's own counters and the battery gauge." }
        if power.onBattery, let since = power.since {
            text += " Battery % counts since \(TimeText.clock(since))."
        }
        return text
    }

    private func subtitle(for app: AppEntry) -> String? {
        var parts: [String] = []
        if power.onBattery, power.since != nil, let capacity = power.batteryWh, capacity > 0, app.usedWh > 0 {
            // Under 1% says nothing a row's watts don't (and every idle app would carry it).
            let percent = app.usedWh / capacity * 100
            if percent >= 1 { parts.append("\(Int(percent.rounded()))% of battery") }
        }
        if app.gpuWatts >= 0.3 {
            parts.append("\(Self.wattsLabel(app.gpuWatts)) of it graphics")
        } else if app.gpuBusy >= 0.15 {
            parts.append("GPU \(Int((app.gpuBusy * 100).rounded()))%")
        }
        // A build tool's figure is mostly the compiler runs it started; say so, or it looks wrong.
        if app.startedShare >= 0.5 { parts.append("mostly what it started") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func wattsLabel(_ watts: Double) -> String {
        watts < 0.1 ? "<0.1 W" : DeviceBattery.wattsText(watts)
    }
}

/// One line of "where the rest goes": an icon, what it is, and its watts. Quieter than an app row.
struct PowerRestRow: View {
    let symbol: String
    let title: String
    let subtitle: String
    let watts: String

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Theme.glyphBackground)
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(Theme.textSecondary)
            }
            .frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(Theme.textSecondary)
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundColor(Theme.textTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            Text(watts)
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundColor(Theme.textSecondary)
        }
    }
}

struct AppPowerRow: View {
    let app: AppEntry
    let subtitle: String?

    private var heavy: Bool { app.watts >= AppPowerTracker.heavyEnterWatts }

    var body: some View {
        HStack(spacing: 10) {
            AppIconView(path: app.path, size: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(app.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(Theme.textPrimary)
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundColor(Theme.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            Text(PowerByAppSection.wattsLabel(app.watts))
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundColor(heavy ? Theme.low : app.watts < 0.1 ? Theme.textTertiary : Theme.textPrimary)
        }
    }
}

// MARK: - A phone's or tablet's heavy app

/// The same alert as the Mac's, for an app on a phone or tablet. Compact: those apps have no icon here.
struct PhoneHeavyCard: View {
    let app: PhoneApp

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "flame.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(Theme.low)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text("HEAVY DRAIN")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.8)
                    .foregroundColor(Theme.low)
                Text(app.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(Theme.textPrimary)
                    .lineLimit(1)
                Text("\(app.percent)% of the battery since charge")
                    .font(.system(size: 10.5))
                    .foregroundColor(Theme.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            if let watts = app.watts, watts >= 0.1 {
                HStack(alignment: .firstTextBaseline, spacing: 1) {
                    Text(DeviceBattery.wattsText(watts).split(separator: " ").first.map(String.init) ?? "")
                        .font(.system(size: 22, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundColor(Theme.low)
                    Text("W")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundColor(Theme.textSecondary)
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.low.opacity(0.45), lineWidth: 1)
        )
    }
}
