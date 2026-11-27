import IOKit.ps
import SwiftUI
import WidgetKit

// MARK: - Data
//
// The widget runs sandboxed in its own process. It asks the running Batty app for
// everything over localhost (the same /status the phones use). If the app isn't running it
// still shows this Mac's own battery, read directly.

private struct WireDevice: Codable {
    let name: String
    let kind: String
    let percent: Int
    let charging: Bool
    let watts: Double?
}

private struct WirePhone: Codable {
    let deviceId: String
    let updatedAt: Double
    let devices: [WireDevice]
}

private struct WireStatus: Codable {
    let devices: [WireDevice]
    let phones: [WirePhone]?
    /// Names and order picked in the panel (keys: reported name, lower-cased).
    let labels: [String: String]?
    let orders: [String: [String]]?
    let hidden: [String]?
}

struct Row: Identifiable, Hashable {
    let id: Int
    let name: String
    let kind: String
    let percent: Int
    let charging: Bool
    let stale: Bool
    /// Watts going into its battery (fresh and charging only).
    var watts: Double? = nil

    var isLow: Bool { percent <= 20 && !charging }

    var wattsText: String? {
        guard charging, !stale, let watts, watts > 0 else { return nil }
        return watts >= 10 ? "\(Int(watts.rounded())) W" : String(format: "%.1f W", watts)
    }

    var symbol: String {
        switch kind {
        case "mac": return "laptopcomputer"
        case "phone": return "smartphone"
        case "tablet": return "ipad.landscape"
        case "headphones": return "headphones"
        case "earbuds": return "earbuds"
        case "mouse": return "computermouse"
        case "trackpad": return "rectangle.and.hand.point.up.left"
        case "keyboard": return "keyboard"
        case "watch": return "applewatch"
        case "speaker": return "hifispeaker"
        case "controller": return "gamecontroller"
        default: return "dot.radiowaves.left.and.right"
        }
    }
}

struct Entry: TimelineEntry {
    let date: Date
    let rows: [Row]
}

enum Source {
    static let staleAfter: TimeInterval = 40 * 60

    static func load() async -> [Row] {
        if let rows = await fromApp(), !rows.isEmpty { return rows }
        return ownBattery().map { [$0] } ?? []
    }

    private static func fromApp() async -> [Row]? {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:47821/status")!)
        request.timeoutInterval = 3
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let status = try? JSONDecoder().decode(WireStatus.self, from: data) else { return nil }
        var rows: [Row] = []
        let labels = status.labels ?? [:]
        let orders = status.orders ?? [:]
        let hidden = Set(status.hidden ?? [])
        func key(_ name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        // Same order as the panel: the user's first, anything unplaced after, as reported.
        func sorted<T>(_ items: [T], _ list: String, _ key: (T) -> String) -> [T] {
            let order = orders[list] ?? []
            return items.enumerated().sorted { a, b in
                (order.firstIndex(of: key(a.element)) ?? order.count + a.offset)
                    < (order.firstIndex(of: key(b.element)) ?? order.count + b.offset)
            }.map(\.element)
        }
        func add(_ d: WireDevice, stale: Bool) {
            // Hidden in the panel: not on the desktop either (the Mac's own card can't be hidden).
            if d.kind != "mac" && hidden.contains(key(d.name)) { return }
            rows.append(Row(id: rows.count, name: labels[key(d.name)] ?? shortName(d.name), kind: d.kind,
                            percent: d.percent, charging: d.charging, stale: stale, watts: d.watts))
        }
        // The Mac, then its Bluetooth accessories, then each phone/tablet with its own.
        status.devices.filter { $0.kind == "mac" }.forEach { add($0, stale: false) }
        sorted(status.devices.filter { $0.kind != "mac" }, "bluetooth") { key($0.name) }.forEach { add($0, stale: false) }
        let now = Date().timeIntervalSince1970 * 1000
        for phone in sorted(status.phones ?? [], "phones", { $0.deviceId }) {
            let stale = now - phone.updatedAt > staleAfter * 1000
            sorted(phone.devices, "phone:\(phone.deviceId)") { key($0.name) }.forEach { add($0, stale: stale) }
        }
        return rows
    }

    /// The Mac's internal battery straight from IOPowerSources.
    private static func ownBattery() -> Row? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in list {
            guard let d = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = d[kIOPSCurrentCapacityKey] as? Int,
                  let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            return Row(id: 0, name: Host.current().localizedName ?? "Mac", kind: "mac",
                       percent: current * 100 / max, charging: d[kIOPSIsChargingKey] as? Bool ?? false, stale: false)
        }
        return nil
    }

    /// "Sam's Tab S9 Ultra" → "Tab S9 Ultra".
    static func shortName(_ name: String) -> String {
        name.replacingOccurrences(of: #"^\S+['’]s\s+"#, with: "", options: .regularExpression)
    }

    static let sampleRows: [Row] = sample
    static let sample: [Row] = [
        Row(id: 0, name: "MacBook Pro", kind: "mac", percent: 84, charging: false, stale: false),
        Row(id: 1, name: "WH-1000XM5", kind: "headphones", percent: 90, charging: false, stale: false),
        Row(id: 2, name: "Pixel 10 Pro Fold", kind: "phone", percent: 72, charging: true, stale: false),
        Row(id: 3, name: "Tab S9 Ultra", kind: "tablet", percent: 41, charging: false, stale: false),
        Row(id: 4, name: "MX Anywhere 3", kind: "mouse", percent: 14, charging: false, stale: false),
    ]
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry { Entry(date: .now, rows: Source.sample) }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        if context.isPreview { return completion(placeholder(in: context)) }
        Task { completion(Entry(date: .now, rows: await Source.load())) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        Task {
            let entry = Entry(date: .now, rows: await Source.load())
            // The app also asks WidgetKit to reload whenever a number changes.
            completion(Timeline(entries: [entry], policy: .after(.now.addingTimeInterval(15 * 60))))
        }
    }
}

// MARK: - Look

private enum Palette {
    static let background = Color(red: 0x0B / 255, green: 0x0B / 255, blue: 0x0C / 255)
    static let text = Color(red: 0xF4 / 255, green: 0xF4 / 255, blue: 0xF0 / 255)
    static let muted = Color(red: 0x8E / 255, green: 0x8E / 255, blue: 0x89 / 255)
    static let track = Color(red: 0x22 / 255, green: 0x22 / 255, blue: 0x24 / 255)
    static let low = Color(red: 1, green: 0x45 / 255, blue: 0x3A / 255)
    static let charging = Color(red: 0x32 / 255, green: 0xD7 / 255, blue: 0x4B / 255)
}

private struct LevelBar: View {
    let row: Row
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.track)
                Capsule()
                    .fill(row.charging ? Palette.charging : row.isLow ? Palette.low : Palette.text)
                    .frame(width: max(3, geo.size.width * CGFloat(row.percent) / 100))
            }
        }
        .frame(height: 3)
    }
}

/// "72" with a small, muted "%". The number is the point.
private func number(_ row: Row, size: CGFloat, weight: Font.Weight, percentSize: CGFloat) -> Text {
    Text("\(row.percent)")
        .font(.system(size: size, weight: weight).monospacedDigit())
        .foregroundColor(row.isLow ? Palette.low : Palette.text)
    + Text("%")
        .font(.system(size: percentSize, weight: .regular))
        .foregroundColor(Palette.muted)
}

private struct RowView: View {
    let row: Row
    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: row.symbol)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(Palette.muted)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Text(row.name)
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(Palette.text.opacity(0.88))
                        .lineLimit(1)
                    if let watts = row.wattsText {
                        Spacer(minLength: 0)
                        Text(watts)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Palette.charging)
                            .lineLimit(1)
                    }
                }
                LevelBar(row: row)
            }
            number(row, size: 17, weight: .semibold, percentSize: 10)
                .frame(minWidth: 40, alignment: .trailing)
        }
        .opacity(row.stale ? 0.38 : 1)
    }
}

private struct Hero: View {
    let row: Row
    var size: CGFloat = 40
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: row.symbol).font(.system(size: 11))
                Text(row.name).font(.system(size: 11)).lineLimit(1)
                if let watts = row.wattsText {
                    Text(watts).font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.charging)
                }
            }
            .foregroundStyle(Palette.muted)
            Spacer(minLength: 6)
            number(row, size: size, weight: .light, percentSize: size * 0.42)
            LevelBar(row: row).padding(.top, 10)
        }
    }
}

private struct Empty: View {
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "battery.75percent").font(.system(size: 18, weight: .light))
            Text("Open Batty").font(.system(size: 11))
        }
        .foregroundStyle(Palette.muted)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct WidgetView: View {
    @Environment(\.widgetFamily) private var systemFamily
    let entry: Entry
    /// Only for rendering previews outside WidgetKit.
    var familyOverride: WidgetFamily? = nil
    private var family: WidgetFamily { familyOverride ?? systemFamily }

    var body: some View {
        content
            .containerBackground(Palette.background, for: .widget)
    }

    @ViewBuilder private var content: some View {
        if let first = entry.rows.first {
            switch family {
            case .systemSmall:
                Hero(row: first)
            case .systemLarge, .systemExtraLarge:
                VStack(alignment: .leading, spacing: 0) {
                    Hero(row: first, size: 52).frame(height: 104)
                    VStack(spacing: 14) {
                        ForEach(entry.rows.dropFirst().prefix(7)) { RowView(row: $0) }
                    }
                    .padding(.top, 22)
                    Spacer(minLength: 0)
                }
            default:
                let rows = Array(entry.rows.prefix(4))
                VStack(spacing: 0) {
                    ForEach(rows.indices, id: \.self) { i in
                        RowView(row: rows[i])
                        if i < rows.count - 1 { Spacer(minLength: 0) }
                    }
                }
                .frame(maxHeight: rows.count < 3 ? 90 : .infinity)
            }
        } else {
            Empty()
        }
    }
}

// MARK: - Widget

struct BatteriesWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "Batteries", provider: Provider()) { WidgetView(entry: $0) }
            .configurationDisplayName("Batteries")
            .description("Every device's battery, at a glance.")
            .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

#if !WIDGET_PREVIEW
@main
#endif
struct BatteryWidgetBundle: WidgetBundle {
    var body: some Widget { BatteriesWidget() }
}
