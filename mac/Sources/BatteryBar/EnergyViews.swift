import SwiftUI

/// "Energy used": what the whole Mac has used since it started up, over the last 24 hours and the
/// last 7 days, with the last 24 hours as a small graph. Same idea as the Windows app's energy tiles.
struct EnergySection: View {
    let energy: EnergySummary
    @Binding var collapsed: Bool

    var body: some View {
        if energy.available {
            DeviceSection(title: "Energy used", collapsed: $collapsed,
                          collapsedSummary: Text("24 h · \(EnergySummary.energyText(energy.dayWh))")) {
                card
            }
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                tile("Uptime", energy.bootWh, "up \(EnergySummary.durationText(energy.uptime))")
                tile("Last 24 h", energy.dayWh, average(energy.dayWh, energy.daySeconds))
                tile("Last 7 days", energy.weekWh, weekSubtitle)
            }
            EnergySpark(values: energy.spark)
                .frame(height: 38)
            HStack {
                Text("24 h ago")
                Spacer()
                if energy.bootPeakW > 0, let average = energy.bootAverageW {
                    Text("Uptime: peak \(DeviceBattery.wattsText(energy.bootPeakW)) · average \(DeviceBattery.wattsText(average))")
                }
                Spacer()
                Text("now")
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundColor(Theme.textTertiary)
            .monospacedDigit()
            Text("The whole Mac, counted while Batrón runs: the battery's own draw on battery, the charger's input less what goes into the battery when plugged in. Time asleep isn't counted.")
                .font(.system(size: 10))
                .foregroundColor(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground()
    }

    private func tile(_ title: String, _ wh: Double, _ subtitle: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundColor(Theme.textSecondary)
            Text(EnergySummary.energyText(wh))
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(Theme.textPrimary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(subtitle ?? " ")
                .font(.system(size: 10))
                .foregroundColor(Theme.textTertiary)
                .monospacedDigit()
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.glyphBackground))
    }

    private func average(_ wh: Double, _ seconds: Double) -> String? {
        seconds >= 60 ? "avg \(DeviceBattery.wattsText(wh * 3600 / seconds))" : nil
    }

    /// Until a week has been counted, say since when it has.
    private var weekSubtitle: String? {
        if let first = energy.firstSlot, Date().timeIntervalSince(first) < 6.5 * 24 * 3600 {
            return "since " + first.formatted(.dateTime.month(.abbreviated).day())
        }
        return average(energy.weekWh, energy.weekSeconds)
    }
}

/// The last 24 hours in 10-minute averages: a line where the Mac was awake, gaps where it wasn't.
struct EnergySpark: View {
    let values: [Double?]

    var body: some View {
        GeometryReader { geo in
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Theme.glyphBackground.opacity(0.5))
                line(in: geo.size)
                    .stroke(Theme.textPrimary, style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
            }
        }
    }

    private func line(in size: CGSize) -> Path {
        let top = max(values.compactMap { $0 }.max() ?? 0, 1)
        let step = values.count > 1 ? size.width / CGFloat(values.count - 1) : 0
        func point(_ i: Int, _ w: Double) -> CGPoint {
            CGPoint(x: CGFloat(i) * step, y: size.height - 3 - CGFloat(w / top) * (size.height - 6))
        }
        var path = Path()
        var drawing = false
        for (i, value) in values.enumerated() {
            guard let w = value else { drawing = false; continue }
            let p = point(i, w)
            if drawing {
                path.addLine(to: p)
            } else {
                path.move(to: p)
                // A lone 10 minutes still shows, as a short dash.
                if i + 1 >= values.count || values[i + 1] == nil { path.addLine(to: CGPoint(x: p.x + max(step, 2), y: p.y)) }
            }
            drawing = true
        }
        return path
    }
}

extension EnergySummary {
    /// Made-up numbers for previews and screenshots.
    static var sample: EnergySummary {
        var spark = [Double?](repeating: nil, count: 144)
        for i in 40..<144 { spark[i] = 9 + 6 * sin(Double(i) / 7) + (i > 120 ? 14 : 0) }
        return EnergySummary(uptime: 3 * 86400 + 4 * 3600, bootWh: 612, bootSeconds: 41 * 3600, bootPeakW: 58,
                             dayWh: 214, daySeconds: 17 * 3600, weekWh: 1180, weekSeconds: 80 * 3600,
                             firstSlot: Date().addingTimeInterval(-8 * 86400), spark: spark)
    }
}
