import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WidgetKit

/// The names, order and hidden batteries picked in the panel. A battery is matched by the name
/// it reports, lower-cased (the same key the Android app uses), so a choice sticks across
/// reconnects. The desktop widget gets all three through /status.
@MainActor
final class Customization: ObservableObject {
    static let shared = Customization()

    /// List ids for `orders`.
    static let bluetoothList = "bluetooth"
    static let phonesList = "phones"
    static func phoneList(_ deviceId: String) -> String { "phone:\(deviceId)" }

    /// Edit mode: drag to reorder, click a name to rename, click the eye to hide.
    @Published var editing = false
    /// Key of the battery whose name is being typed.
    @Published private(set) var renaming: String?
    /// The row being dragged (drag and drop only carries text; this says which list it's from).
    var dragging: String?

    /// Key → the user's name.
    @Published private(set) var names: [String: String]
    /// List id → keys in the user's order. "bluetooth" (the Mac's accessories), "phones"
    /// (the phone and tablet sections, by device id), "phone:<id>" (rows inside one section).
    @Published private(set) var orders: [String: [String]]
    /// Keys left out of the panel, the widget and the menu bar level (shown dimmed while editing).
    /// One key covers a battery everywhere it shows up, like a rename.
    @Published private(set) var hidden: Set<String>

    private static let namesKey = "deviceNames"
    private static let ordersKey = "deviceOrders"
    private static let hiddenKey = "deviceHidden"

    private init() {
        names = UserDefaults.standard.dictionary(forKey: Self.namesKey) as? [String: String] ?? [:]
        orders = UserDefaults.standard.dictionary(forKey: Self.ordersKey) as? [String: [String]] ?? [:]
        hidden = Set(UserDefaults.standard.stringArray(forKey: Self.hiddenKey) ?? [])
    }

    static func key(_ reportedName: String) -> String {
        reportedName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func displayName(_ reported: String) -> String { names[Self.key(reported)] ?? reported }

    func isRenamed(_ reported: String) -> Bool { names[Self.key(reported)] != nil }

    // MARK: - Renaming

    func beginRename(_ reported: String) {
        renaming = Self.key(reported)
        // Typing needs the panel to be the key window (it never activates the app).
        NSApp.windows.first { $0 is BatteryPanel }?.makeKey()
    }

    func cancelRename() { renaming = nil }

    /// Empty or the reported name itself → back to the reported name.
    func rename(_ reported: String, to newName: String?) {
        let key = Self.key(reported)
        let trimmed = (newName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == reported {
            names[key] = nil
        } else {
            names[key] = trimmed
        }
        if renaming == key { renaming = nil }
        UserDefaults.standard.set(names, forKey: Self.namesKey)
        WidgetCenter.shared.reloadAllTimelines()
    }

    // MARK: - Hiding

    func isHidden(_ reported: String) -> Bool { hidden.contains(Self.key(reported)) }

    func setHidden(_ reported: String, _ hide: Bool) {
        let key = Self.key(reported)
        if hide { hidden.insert(key) } else { hidden.remove(key) }
        UserDefaults.standard.set(hidden.sorted(), forKey: Self.hiddenKey)
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// What a list shows: everything while editing (hidden ones dimmed), otherwise only the rest.
    func shown(_ devices: [DeviceBattery]) -> [DeviceBattery] {
        editing ? devices : devices.filter { !hidden.contains(Self.key($0.name)) }
    }

    func endEditing() {
        editing = false
        renaming = nil
        dragging = nil
    }

    // MARK: - Order

    /// The user's order first; anything they haven't placed keeps its usual position after.
    func sorted<T>(_ items: [T], list: String, key: (T) -> String) -> [T] {
        let order = orders[list] ?? []
        var rank: [String: Int] = [:]
        for (i, k) in order.enumerated() { rank[k] = i }
        return items.enumerated()
            .sorted { a, b in
                (rank[key(a.element)] ?? order.count + a.offset) < (rank[key(b.element)] ?? order.count + b.offset)
            }
            .map(\.element)
    }

    /// Drag: `key` takes `target`'s place in `current` (the list as shown).
    func move(_ key: String, onto target: String, in list: String, current: [String]) {
        guard key != target, let from = current.firstIndex(of: key), let to = current.firstIndex(of: target) else { return }
        var keys = current
        keys.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        save(keys, in: list)
    }

    /// Menu and arrows: one step up (-1) or down (+1) past the next row on screen (`shown`),
    /// so a hidden battery in between keeps its place in `current`.
    func move(_ key: String, by offset: Int, in list: String, current: [String], shown: [String]? = nil) {
        let shown = shown ?? current
        guard let from = shown.firstIndex(of: key), shown.indices.contains(from + offset) else { return }
        move(key, onto: shown[from + offset], in: list, current: current)
    }

    /// Batteries that aren't around right now (headphones off) keep their place next to the
    /// one they followed.
    private func save(_ keys: [String], in list: String) {
        var result = keys
        var previous: String?
        for key in orders[list] ?? [] {
            if !result.contains(key) {
                let at = previous.flatMap { result.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
                result.insert(key, at: at)
            }
            previous = key
        }
        orders[list] = result
        UserDefaults.standard.set(orders, forKey: Self.ordersKey)
        WidgetCenter.shared.reloadAllTimelines()
    }
}

// MARK: - Panel pieces

/// A battery's name. In edit mode, click it to type a new one (Return saves, Esc cancels).
struct NameLabel: View {
    let reported: String
    var size: CGFloat = 13
    @ObservedObject private var custom = Customization.shared
    @State private var text = ""
    @FocusState private var focused: Bool

    private var key: String { Customization.key(reported) }

    var body: some View {
        if custom.renaming == key {
            TextField(reported, text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: size, weight: .medium))
                .foregroundColor(Theme.textPrimary)
                .focused($focused)
                .onSubmit { custom.rename(reported, to: text) }
                // Clicking somewhere else in the panel keeps what was typed.
                .onChange(of: focused) { isFocused in
                    if !isFocused && custom.renaming == key { custom.rename(reported, to: text) }
                }
                .onAppear {
                    text = custom.displayName(reported)
                    DispatchQueue.main.async { focused = true }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Theme.glyphBackground))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Theme.textPrimary.opacity(0.25), lineWidth: 1))
        } else {
            Text(custom.displayName(reported))
                .font(.system(size: size, weight: .medium))
                .foregroundColor(Theme.textPrimary)
                .lineLimit(1)
                .padding(.horizontal, custom.editing ? 6 : 0)
                .padding(.vertical, custom.editing ? 3 : 0)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.white.opacity(custom.editing ? 0.12 : 0), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                )
                .contentShape(Rectangle())
                .onTapGesture { if custom.editing { custom.beginRename(reported) } }
                .help(custom.editing ? "Click to rename" : "")
        }
    }
}

extension View {
    /// Right-click menu for a battery row: rename, hide, and move within its list.
    /// `keys`: the whole list in order; `shown`: the rows on screen right now.
    @MainActor
    func batteryMenu(reported: String, list: String, keys: [String], shown: [String]) -> some View {
        let custom = Customization.shared
        let key = Customization.key(reported)
        let index = shown.firstIndex(of: key)
        let hidden = custom.isHidden(reported)
        return contextMenu {
            Button("Rename…") { custom.beginRename(reported) }
            if custom.isRenamed(reported) {
                Button("Use Original Name") { custom.rename(reported, to: nil) }
            }
            Button(hidden ? "Show" : "Hide") { custom.setHidden(reported, !hidden) }
            if shown.count > 1 {
                Divider()
                Button("Move Up") { custom.move(key, by: -1, in: list, current: keys, shown: shown) }
                    .disabled(index == 0)
                Button("Move Down") { custom.move(key, by: 1, in: list, current: keys, shown: shown) }
                    .disabled(index == shown.count - 1)
            }
        }
    }

    /// Edit mode: drag this row onto another row of the same list to take its place.
    @MainActor @ViewBuilder
    func reorderable(_ key: String, list: String, keys: [String], editing: Bool) -> some View {
        if editing && keys.count > 1 {
            onDrag {
                Customization.shared.dragging = key
                return NSItemProvider(object: key as NSString)
            }
            .onDrop(of: [UTType.text], delegate: RowDrop(key: key, list: list, keys: keys))
        } else {
            self
        }
    }
}

/// Moves the dragged row as soon as it passes over another, so the list opens a gap live.
struct RowDrop: DropDelegate {
    let key: String
    let list: String
    let keys: [String]

    func validateDrop(info: DropInfo) -> Bool {
        MainActor.assumeIsolated { Customization.shared.dragging.map(keys.contains) ?? false }
    }

    func dropEntered(info: DropInfo) {
        MainActor.assumeIsolated {
            let custom = Customization.shared
            guard let dragging = custom.dragging, dragging != key, keys.contains(dragging) else { return }
            withAnimation(.easeInOut(duration: 0.15)) {
                custom.move(dragging, onto: key, in: list, current: keys)
            }
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        MainActor.assumeIsolated { Customization.shared.dragging = nil }
        return true
    }
}
