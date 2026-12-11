import SwiftUI

/// "Energy used": what the whole Mac has used in the last hour, the last 24 hours, the last 7 days
/// and since it started up, with the last 24 hours as a graph. Same idea as the Windows app's tiles.
struct EnergySection: View {
    let energy: EnergySummary
    @Binding var collapsed: Bool

    var body: some View {
        if energy.available {
            DeviceSection(title: "Energy used", collapsed: $collapsed,
                          collapsedSummary: Text("1 h · \(EnergySummary.energyText(energy.hourWh))")) {
                card
            }
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    EnergyTile(title: "Last hour", wh: energy.hourWh, subtitle: average(energy.hourWh, energy.hourSeconds))
                    EnergyTile(title: "Last 24 hours", wh: energy.dayWh, subtitle: average(energy.dayWh, energy.daySeconds))
                }
                HStack(spacing: 8) {
                    EnergyTile(title: "Last 7 days", wh: energy.weekWh, subtitle: weekSubtitle)
                    EnergyTile(title: "Since start-up", wh: energy.bootWh, subtitle: "counted " + EnergySummary.durationText(energy.bootSeconds))
                }
            }
            EnergyGraph(values: energy.spark)
            if let caption {
                Text(caption)
                    .font(.system(size: 11))
                    .foregroundColor(Theme.textSecondary)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground()
        .help("The whole Mac, counted while Batrón runs. On battery it's the battery's own reading; while charging it's the charger's input less what goes into the battery, an estimate. Time asleep isn't counted.")
    }

    private func average(_ wh: Double, _ seconds: Double) -> String? {
        seconds >= 60 ? "avg " + DeviceBattery.wattsText(wh * 3600 / seconds) : nil
    }

    /// Until a week has been counted, say since when it has.
    private var weekSubtitle: String? {
        if let first = energy.firstSlot, Date().timeIntervalSince(first) < 6.5 * 24 * 3600 {
            return "since " + first.formatted(.dateTime.month(.abbreviated).day())
        }
        return average(energy.weekWh, energy.weekSeconds)
    }

    private var caption: String? {
        guard energy.bootPeakW > 0, let average = energy.bootAverageW else { return nil }
        // The Mac may have been up long before Batrón began counting: say both.
        return "Up \(EnergySummary.durationText(energy.uptime)) · peak \(DeviceBattery.wattsText(energy.bootPeakW)) · average \(DeviceBattery.wattsText(average))"
    }
}

/// One figure: what it covers, the number big with its unit small beside it, and a line under it.
struct EnergyTile: View {
    let title: String
    let wh: Double
    let subtitle: String?

    var body: some View {
        let parts = EnergySummary.energyParts(wh)
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(Theme.textSecondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(parts.number)
                    .font(.system(size: 21, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(Theme.textPrimary)
                Text(parts.unit)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundColor(Theme.textSecondary)
            }
            .lineLimit(1)
            .fixedSize()
            Text(subtitle ?? " ")
                .font(.system(size: 11))
                .foregroundColor(Theme.textSecondary)
                .monospacedDigit()
                .lineLimit(1)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.glyphBackground.opacity(0.7)))
    }
}

/// The last 24 hours in 10-minute averages: a smooth line over a soft fill where the Mac was awake,
/// nothing where it wasn't, on a scale that ends at a round number of watts.
struct EnergyGraph: View {
    let values: [Double?]

    static let height: CGFloat = 62
    private static let dot: CGFloat = 5

    /// A round number of watts with some room above the highest point.
    static func scaleTop(_ highest: Double) -> Double {
        let wanted = highest * 1.12
        for step in [5.0, 10, 15, 20, 30, 40, 50, 60, 80, 100, 150, 200, 300] where wanted <= step { return step }
        return 400
    }

    private var top: Double { Self.scaleTop(values.compactMap { $0 }.max() ?? 0) }

    var body: some View {
        VStack(spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("Last 24 hours")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(Theme.textSecondary)
                Spacer()
                Text("scale 0 to \(Int(top)) W")
                    .font(.system(size: 10.5))
                    .foregroundColor(Theme.textTertiary)
                    .monospacedDigit()
            }
            GeometryReader { geo in
                plot(in: geo.size)
            }
            .frame(height: Self.height)
            HStack {
                ForEach(["24h", "18h", "12h", "6h", "now"], id: \.self) { label in
                    Text(label)
                    if label != "now" { Spacer(minLength: 0) }
                }
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundColor(Theme.textTertiary)
            .monospacedDigit()
        }
    }

    private func plot(in size: CGSize) -> some View {
        let runs = self.runs(in: size)
        let fill = LinearGradient(colors: [Theme.textPrimary.opacity(0.26), Theme.textPrimary.opacity(0.015)],
                                  startPoint: .top, endPoint: .bottom)
        return ZStack(alignment: .topLeading) {
            // Top, middle and bottom of the scale, each on a whole point so they stay crisp.
            ForEach(0..<3, id: \.self) { row in
                Rectangle()
                    .fill(Color.white.opacity(row == 2 ? 0.14 : 0.055))
                    .frame(height: 1)
                    .offset(y: (CGFloat(row) * (size.height - 1) / 2).rounded())
            }
            area(runs, bottom: size.height - 1).fill(fill)
            line(runs).stroke(Theme.textPrimary, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            if let end = runs.last?.last, values.last.flatMap({ $0 }) != nil {
                Circle()
                    .fill(Theme.textPrimary)
                    .frame(width: Self.dot, height: Self.dot)
                    .position(end)
            }
        }
    }

    /// The stretches with readings, as points (a gap in the readings ends a stretch).
    private func runs(in size: CGSize) -> [[CGPoint]] {
        let count = values.count
        guard count > 1 else { return [] }
        let inset = Self.dot / 2
        let step = (size.width - inset * 2) / CGFloat(count - 1)
        let usable = size.height - 4
        let top = self.top
        var runs: [[CGPoint]] = []
        var current: [CGPoint] = []
        for (index, value) in values.enumerated() {
            guard let watts = value else {
                if !current.isEmpty { runs.append(current); current = [] }
                continue
            }
            let level = CGFloat(min(1, max(0, watts / top)))
            current.append(CGPoint(x: inset + CGFloat(index) * step, y: size.height - 2 - level * usable))
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }

    /// One stretch as a rounded line: straight to the halfway points, curved through the readings.
    private func trace(_ points: [CGPoint], into path: inout Path) {
        guard let first = points.first, let last = points.last else { return }
        path.move(to: first)
        if points.count == 1 {
            // A lone 10 minutes still shows, as a short dash.
            path.addLine(to: CGPoint(x: first.x + 3, y: first.y))
            return
        }
        for index in 1..<points.count {
            let before = points[index - 1], here = points[index]
            let middle = CGPoint(x: (before.x + here.x) / 2, y: (before.y + here.y) / 2)
            if index == 1 { path.addLine(to: middle) } else { path.addQuadCurve(to: middle, control: before) }
        }
        path.addLine(to: last)
    }

    private func line(_ runs: [[CGPoint]]) -> Path {
        var path = Path()
        for run in runs { trace(run, into: &path) }
        return path
    }

    private func area(_ runs: [[CGPoint]], bottom: CGFloat) -> Path {
        var path = Path()
        for run in runs {
            guard let first = run.first, let last = run.last else { continue }
            trace(run, into: &path)
            let right = run.count == 1 ? first.x + 3 : last.x
            path.addLine(to: CGPoint(x: right, y: bottom))
            path.addLine(to: CGPoint(x: first.x, y: bottom))
            path.closeSubpath()
        }
        return path
    }
}

extension EnergySummary {
    /// Made-up numbers for previews and screenshots.
    static var sample: EnergySummary {
        var spark = [Double?](repeating: nil, count: 144)
        for i in 0..<144 where !(52..<70).contains(i) {
            let x = Double(i)
            spark[i] = 11 + 5 * sin(x / 6) + 3 * sin(x / 2.3) + (i > 118 ? 16 : 0) + (i > 20 && i < 34 ? 9 : 0)
        }
        return EnergySummary(uptime: 3 * 86400 + 4 * 3600, bootWh: 612, bootSeconds: 41 * 3600, bootPeakW: 58,
                             hourWh: 27.4, hourSeconds: 3600,
                             dayWh: 214, daySeconds: 17 * 3600, weekWh: 1180, weekSeconds: 80 * 3600,
                             firstSlot: Date().addingTimeInterval(-8 * 86400), spark: spark)
    }
}
