import IOKit.ps
import SwiftUI
import WidgetKit

// MARK: - Data
//
// The widget runs sandboxed in its own process. It asks the running Batron app for
// everything over localhost (the same /status the phones use). If the app isn't running it
// still shows this Mac's own battery, read directly.

private struct WireDevice: Codable {
    let name: String
    let kind: String
    let percent: Int
    let charging: Bool
    let watts: Double?
    /// The Mac's note, e.g. "Fully charged" for a full battery still on the charger.
    let detail: String?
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
    /// How soon to ask again when nothing tells us to sooner (the app lengthens it only when the Mac
    /// is nearly out of battery).
    let widgetRefreshSeconds: Int?
}

struct Row: Identifiable, Hashable, Codable {
    let id: Int
    let name: String
    let kind: String
    let percent: Int
    let charging: Bool
    let stale: Bool
    /// Watts going into its battery (fresh and charging only).
    var watts: Double? = nil
    /// On the charger without charging (full). Optional: rows saved by older versions lack it.
    var pluggedIn: Bool? = nil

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

    struct Loaded {
        var rows: [Row]
        /// When to come back if nothing asks sooner.
        var refreshSeconds: Int
    }

    private static let cacheKey = "lastRows"

    static func load() async -> Loaded {
        // The app is on this Mac and normally answers at once; a couple of quick retries cover a
        // moment when it is busy.
        for attempt in 0..<3 {
            if let (rows, refresh) = await fromApp(), !rows.isEmpty {
                remember(rows)
                return Loaded(rows: rows, refreshSeconds: refresh ?? 300)
            }
            if attempt < 2 { try? await Task.sleep(nanoseconds: 700_000_000) }
        }
        // The app isn't answering (quitting, restarting, updating). Keep showing what was last known,
        // dimmed as out of date, with this Mac read straight from the system, and try again soon.
        var rows = remembered().map { Row(id: $0.id, name: $0.name, kind: $0.kind, percent: $0.percent,
                                          charging: $0.charging, stale: true, watts: nil) }
        if let own = ownBattery() {
            if let i = rows.firstIndex(where: { $0.kind == "mac" }) {
                rows[i] = Row(id: rows[i].id, name: rows[i].name, kind: "mac", percent: own.percent,
                              charging: own.charging, stale: false)
            } else {
                rows.insert(own, at: 0)
            }
        }
        return Loaded(rows: rows, refreshSeconds: 120)
    }

    private static func remember(_ rows: [Row]) {
        if let data = try? JSONEncoder().encode(rows) { UserDefaults.standard.set(data, forKey: cacheKey) }
    }

    private static func remembered() -> [Row] {
        guard let data = UserDefaults.standard.data(forKey: cacheKey),
              let rows = try? JSONDecoder().decode([Row].self, from: data) else { return [] }
        return rows
    }

    private static func fromApp() async -> ([Row], Int?)? {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:47821/status")!)
        request.timeoutInterval = 2
        // Tells the app this is the widget fetching: its proof that macOS is reloading the widget.
        request.setValue("1", forHTTPHeaderField: "X-Batron-Widget")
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
                            percent: d.percent, charging: d.charging, stale: stale, watts: d.watts,
                            pluggedIn: d.detail == "Fully charged"))
        }
        // The Mac, then its Bluetooth accessories, then each phone/tablet with its own.
        status.devices.filter { $0.kind == "mac" }.forEach { add($0, stale: false) }
        sorted(status.devices.filter { $0.kind != "mac" }, "bluetooth") { key($0.name) }.forEach { add($0, stale: false) }
        let now = Date().timeIntervalSince1970 * 1000
        for phone in sorted(status.phones ?? [], "phones", { $0.deviceId }) {
            let stale = now - phone.updatedAt > staleAfter * 1000
            sorted(phone.devices, "phone:\(phone.deviceId)") { key($0.name) }.forEach { add($0, stale: stale) }
        }
        return (rows, status.widgetRefreshSeconds)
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
                       percent: current * 100 / max, charging: d[kIOPSIsChargingKey] as? Bool ?? false, stale: false,
                       pluggedIn: d[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue)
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
        Task { completion(Entry(date: .now, rows: await Source.load().rows)) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        Task {
            let loaded = await Source.load()
            let entry = Entry(date: .now, rows: loaded.rows)
            // The app also asks WidgetKit to reload the moment something visible changes; this is the
            // safety net (5 minutes normally; longer only when the Mac is nearly out of battery).
            completion(Timeline(entries: [entry], policy: .after(.now.addingTimeInterval(TimeInterval(loaded.refreshSeconds)))))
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
    /// A full battery: sky blue on the charger, deep blue off it (as in the app).
    static let fullOnCharger = Color(red: 0x6A / 255, green: 0xD0 / 255, blue: 1)
    static let fullOnBattery = Color(red: 0x24 / 255, green: 0x59 / 255, blue: 0xC8 / 255)
}

/// Full colour is Batron's own dark card. In the tinted and clear styles (Liquid Glass, and the
/// monochrome desktop style) macOS repaints everything in one colour and keeps only how opaque
/// each layer is: a dark grey and a white come out the same, and red and green are lost. So in
/// those styles levels are told apart by opacity and shape, and low/charging get symbols.
#if WIDGET_PREVIEW
/// Previews only: stands in for the system's tint, which never reaches an offscreen render.
@MainActor var previewAccent: Color?
#else
private let previewAccent: Color? = nil
#endif

private extension WidgetRenderingMode {
    var isGlass: Bool { self != .fullColor }
}

private struct LevelBar: View {
    let row: Row
    var height: CGFloat = 3
    @Environment(\.widgetRenderingMode) private var mode

    var body: some View {
        let glass = mode.isGlass
        let h = glass ? height + 2 : height
        GeometryReader { geo in
            let level = max(h, geo.size.width * CGFloat(min(max(row.percent, 0), 100)) / 100)
            ZStack(alignment: .leading) {
                if glass {
                    // Lowlight: the empty part stays faint, outlined so the whole length reads.
                    Capsule().fill(Color.primary.opacity(0.14))
                    Capsule().strokeBorder(Color.primary.opacity(0.34), lineWidth: 1)
                    // Highlight: the level itself, solid. Tinted styles paint it in the tint.
                    Capsule().fill(previewAccent ?? Color.primary).frame(width: level).widgetAccentable()
                } else {
                    Capsule().fill(Palette.track)
                    Capsule()
                        .fill(barColor)
                        .frame(width: level)
                }
            }
        }
        .frame(height: h)
    }

    private var barColor: Color {
        if row.percent >= 100 { return row.charging || row.pluggedIn == true ? Palette.fullOnCharger : Palette.fullOnBattery }
        return row.charging ? Palette.charging : row.isLow ? Palette.low : Palette.text
    }
}

/// "72" with a small, muted "%". The number is the point. In the glass styles, where red and
/// green don't survive, a bolt marks charging and a "!" marks a low battery.
private func number(_ row: Row, size: CGFloat, weight: Font.Weight, percentSize: CGFloat, glass: Bool) -> Text {
    let digits = Text("\(row.percent)")
        .font(.system(size: size, weight: weight).monospacedDigit())
        .foregroundColor(glass ? .primary : row.isLow ? Palette.low : Palette.text)
    let percent = Text("%")
        .font(.system(size: percentSize, weight: .regular))
        .foregroundColor(glass ? Color.primary.opacity(0.6) : Palette.muted)
    guard glass else { return digits + percent }
    let marker = row.charging ? "bolt.fill" : row.isLow ? "exclamationmark" : nil
    guard let marker else { return digits + percent }
    return Text(Image(systemName: marker))
        .font(.system(size: percentSize, weight: .bold))
        .foregroundColor(.primary)
        + Text(" ").font(.system(size: percentSize * 0.5)) + digits + percent
}

/// "18 W": green in full colour; a bolt and full strength in the glass styles.
private func wattsLabel(_ watts: String, size: CGFloat, glass: Bool) -> Text {
    if glass {
        return Text(Image(systemName: "bolt.fill")) + Text(" " + watts)
    }
    return Text(watts).foregroundColor(Palette.charging)
}

private struct RowView: View {
    let row: Row
    @Environment(\.widgetRenderingMode) private var mode

    var body: some View {
        let glass = mode.isGlass
        HStack(spacing: 11) {
            Image(systemName: row.symbol)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(glass ? Color.primary.opacity(0.7) : Palette.muted)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Text(row.name)
                        .font(.system(size: 12, weight: glass ? .medium : .regular))
                        .foregroundStyle(glass ? Color.primary.opacity(0.92) : Palette.text.opacity(0.88))
                        .lineLimit(1)
                    if let watts = row.wattsText {
                        Spacer(minLength: 0)
                        wattsLabel(watts, size: 10, glass: glass)
                            .font(.system(size: 10, weight: .semibold))
                            .lineLimit(1)
                    }
                }
                LevelBar(row: row)
            }
            number(row, size: 17, weight: .semibold, percentSize: 10, glass: glass)
                .frame(minWidth: 40, alignment: .trailing)
        }
        .opacity(row.stale ? 0.38 : 1)
    }
}

private struct Hero: View {
    let row: Row
    var size: CGFloat = 40
    @Environment(\.widgetRenderingMode) private var mode

    var body: some View {
        let glass = mode.isGlass
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: row.symbol).font(.system(size: 11))
                Text(row.name).font(.system(size: 11, weight: glass ? .medium : .regular)).lineLimit(1)
                if let watts = row.wattsText {
                    wattsLabel(watts, size: 11, glass: glass).font(.system(size: 11, weight: .semibold))
                }
            }
            .foregroundStyle(glass ? Color.primary.opacity(0.75) : Palette.muted)
            Spacer(minLength: 6)
            number(row, size: size, weight: glass ? .regular : .light, percentSize: size * 0.42, glass: glass)
            LevelBar(row: row, height: glass ? 4 : 3).padding(.top, 10)
        }
    }
}

private struct Empty: View {
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "battery.75percent").font(.system(size: 18, weight: .light))
            Text("Open Batrón").font(.system(size: 11))
        }
        .foregroundStyle(.secondary)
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
