import ServiceManagement
import SwiftUI

/// The "…" options menu, shown as a native pop-up menu.
@MainActor
final class MoreMenu: NSObject {
    static let shared = MoreMenu()
    private weak var store: BatteryStore?

    func show(store: BatteryStore) {
        self.store = store
        let menu = NSMenu()

        if let ip = store.tailscaleIP {
            let title = "Copy Tailscale Address  (\(store.tailscaleName ?? ip))"
            let copy = NSMenuItem(title: title, action: #selector(copyTailscale), keyEquivalent: "")
            copy.target = self
            menu.addItem(copy)
        } else {
            let off = NSMenuItem(title: "Tailscale is off — phones sync on the same Wi‑Fi only", action: nil, keyEquivalent: "")
            off.isEnabled = false
            menu.addItem(off)
        }
        menu.addItem(.separator())

        if PrivilegedHelper.isInstalled() {
            let undo = NSMenuItem(title: "Ask for Password for Low Power, Stay Awake & Fans", action: #selector(uninstallHelper), keyEquivalent: "")
            undo.target = self
            menu.addItem(undo)
        } else {
            let setup = NSMenuItem(title: "Use Low Power, Stay Awake & Fans Without Password…", action: #selector(installHelper), keyEquivalent: "")
            setup.target = self
            menu.addItem(setup)
        }
        menu.addItem(.separator())

        let percentage = NSMenuItem(title: "Show Percentage in Menu Bar", action: #selector(togglePercentage), keyEquivalent: "")
        percentage.state = UserDefaults.standard.bool(forKey: "showPercentage") ? .on : .off
        percentage.target = self
        menu.addItem(percentage)

        let login = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        login.target = self
        menu.addItem(login)

        if !store.phones.isEmpty {
            menu.addItem(.separator())
            let forget = NSMenuItem(title: "Forget Phones", action: #selector(forgetPhones), keyEquivalent: "")
            forget.target = self
            menu.addItem(forget)
        }

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Batrón", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc private func togglePercentage() {
        let defaults = UserDefaults.standard
        defaults.set(!defaults.bool(forKey: "showPercentage"), forKey: "showPercentage")
    }

    @objc private func toggleLogin() {
        if SMAppService.mainApp.status == .enabled {
            try? SMAppService.mainApp.unregister()
        } else {
            try? SMAppService.mainApp.register()
        }
    }

    @objc private func forgetPhones() { store?.forgetPhones() }

    @objc private func installHelper() {
        Task.detached { _ = PrivilegedHelper.install() }
    }

    @objc private func uninstallHelper() {
        Task.detached { _ = PrivilegedHelper.uninstall() }
    }

    @objc private func copyTailscale() {
        guard let ip = store?.tailscaleIP else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ip, forType: .string)
    }

    @objc private func quit() { NSApplication.shared.terminate(nil) }
}

struct BatteryPanelView: View {
    @ObservedObject var store: BatteryStore
    /// Names, order and edit mode.
    @ObservedObject private var custom = Customization.shared
    /// The Bluetooth section's caret. Remembered across launches.
    @AppStorage("bluetoothCollapsed") private var bluetoothCollapsed = false
    /// The "Power by app" list's caret. Folded until opened, to keep the panel short.
    @AppStorage("appsCollapsed") private var appsCollapsed = true
    /// "Energy used": open until folded.
    @AppStorage("energyCollapsed") private var energyCollapsed = false
    /// The fan card under the header, opened with the fan button.
    @State private var fanOpen = CommandLine.arguments.contains("--fan-open")   // the flag is for previews

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(spacing: 0) {
                header

                VStack(spacing: 18) {
                    if custom.editing {
                        Text("Drag a battery to move it. Click a name to rename it, or the eye to hide it.")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 4)
                            .padding(.bottom, -6)
                    }

                    if fanOpen, store.fans.available, !custom.editing {
                        FanCard(fans: store.fans)
                    }

                    if let mac = store.mac {
                        MacHeroCard(
                            device: mac,
                            awake: store.awake,
                            lowPowerMode: store.lowPowerMode,
                            error: store.lowPowerError,
                            editing: custom.editing,
                            onToggleLowPower: { store.toggleLowPowerMode() }
                        )
                    }

                    // An app using a lot of power: said right here, no clicking needed.
                    if !custom.editing, let heavy = store.appPower.snapshot.heavy {
                        HeavyAppCard(heavy: heavy) { appsCollapsed = false }
                    }

                    if !custom.editing {
                        PowerByAppSection(power: store.appPower.snapshot, collapsed: $appsCollapsed) { store.appPower.setWindow(seconds: $0) }
                        EnergySection(energy: store.appPower.energy, collapsed: $energyCollapsed)
                    }

                    let list = Customization.bluetoothList
                    let accessories = custom.sorted(store.macAccessories, list: list) { Customization.key($0.name) }
                    let keys = accessories.map { Customization.key($0.name) }
                    let shownAccessories = custom.shown(accessories)
                    if !shownAccessories.isEmpty {
                        let shown = shownAccessories.map { Customization.key($0.name) }
                        DeviceSection(
                            title: "Bluetooth",
                            // Always open while editing, so every row can be moved.
                            collapsed: custom.editing ? nil : $bluetoothCollapsed,
                            collapsedSummary: bluetoothSummary(shownAccessories)
                        ) {
                            ForEach(shownAccessories) { device in
                                DeviceRow(device: device, editing: custom.editing, hidden: custom.isHidden(device.name))
                                    .reorderable(Customization.key(device.name), list: list, keys: keys, editing: custom.editing)
                                    .batteryMenu(reported: device.name, list: list, keys: keys, shown: shown)
                            }
                        }
                    }

                    let phones = custom.sorted(store.phones, list: Customization.phonesList) { $0.deviceId }
                    let phoneIds = phones.map(\.deviceId)
                    ForEach(Array(phones.enumerated()), id: \.element.id) { index, phone in
                        let list = Customization.phoneList(phone.deviceId)
                        let rows = custom.sorted(phone.devices, list: list) { Customization.key($0.name) }
                        let keys = rows.map { Customization.key($0.name) }
                        let shownRows = custom.shown(rows)
                        let shown = shownRows.map { Customization.key($0.name) }
                        // Every battery in it hidden: the whole section goes.
                        if !shownRows.isEmpty {
                            DeviceSection(
                                title: phone.isTablet ? "Tablet" : "Phone",
                                trailing: phone.isStale
                                    ? "Last seen \(TimeText.ago(phone.receivedAt, now: context.date))"
                                    : TimeText.ago(phone.receivedAt, now: context.date),
                                trailingColor: phone.isStale ? Theme.stale : Theme.textTertiary,
                                moveUp: custom.editing && index > 0
                                    ? { custom.move(phone.deviceId, by: -1, in: Customization.phonesList, current: phoneIds) } : nil,
                                moveDown: custom.editing && index < phones.count - 1
                                    ? { custom.move(phone.deviceId, by: 1, in: Customization.phonesList, current: phoneIds) } : nil
                            ) {
                                ForEach(shownRows) { device in
                                    DeviceRow(device: device, stale: phone.isStale, editing: custom.editing,
                                              hidden: custom.isHidden(device.name))
                                        .reorderable(Customization.key(device.name), list: list, keys: keys, editing: custom.editing)
                                        .batteryMenu(reported: device.name, list: list, keys: keys, shown: shown)
                                }
                                // An app using a lot of this phone's or tablet's battery: said right here.
                                if let heavy = phone.heavy, !phone.isStale, !custom.editing {
                                    PhoneHeavyCard(app: heavy)
                                }
                            }
                        }
                    }

                    if store.phones.isEmpty && !custom.editing {
                        PhoneHint()
                    }

                    if !custom.editing && hiddenCount > 0 {
                        Button { custom.editing = true } label: {
                            Text("\(hiddenCount) hidden  ·  Show")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundColor(Theme.textTertiary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Show hidden batteries so you can bring them back")
                        .padding(.top, -6)
                    }
                }
                .padding(.horizontal, 12)

                footer
            }
        }
        .frame(width: 340)
        .background(Theme.background)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        )
        .environment(\.colorScheme, .dark)
    }

    /// Hidden batteries connected right now (each row once; the Mac's own card can't be hidden).
    private var hiddenCount: Int {
        (store.macAccessories + store.phones.flatMap(\.devices)).filter { custom.isHidden($0.name) }.count
    }

    /// Folded: "3 devices · 1 low", the low part in red. Hidden ones don't count.
    private func bluetoothSummary(_ accessories: [DeviceBattery]) -> Text {
        let count = accessories.count
        let low = accessories.filter(\.isLow).count
        let devices = Text("\(count) \(count == 1 ? "device" : "devices")")
        return low > 0 ? devices + Text(" · ") + Text("\(low) low").foregroundColor(Theme.low) : devices
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Batrón")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(Theme.textPrimary)
            Spacer()
            if store.keyboardLight.available {
                KeyboardLightButton(light: store.keyboardLight)
            }
            if store.fans.available {
                FanButton(fans: store.fans, open: fanOpen) {
                    withAnimation(.easeOut(duration: 0.15)) { fanOpen.toggle() }
                }
            }
            Button {
                if custom.editing { custom.endEditing() } else { custom.editing = true }
            } label: {
                Text(custom.editing ? "Done" : "Edit")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(custom.editing ? Theme.background : Theme.textSecondary)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(Capsule().fill(custom.editing ? Theme.textPrimary : Theme.card))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(custom.editing ? "Finish editing" : "Rename, reorder or hide batteries")

            Button {
                Task { await store.refresh() }
            } label: {
                RefreshGlyph(spinning: store.isRefreshing)
            }
            .buttonStyle(IconButtonStyle())
            .help("Refresh now")

            Button {
                MoreMenu.shared.show(store: store)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(IconButtonStyle())
            .help("Options")
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    private var footer: some View {
        HStack {
            if let last = store.lastRefresh {
                Text("Updated \(TimeText.clock(last))")
            } else {
                Text("Checking…")
            }
            Spacer()
            Text("Auto every 15 min")
        }
        .font(.system(size: 10.5, weight: .medium))
        .foregroundColor(Theme.textTertiary)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

// MARK: - Cards

struct MacHeroCard: View {
    let device: DeviceBattery
    @ObservedObject var awake: AwakeController
    let lowPowerMode: Bool
    var error: String? = nil
    /// Edit mode: the name is renamable and a click no longer toggles Low Power.
    var editing: Bool = false
    let onToggleLowPower: () -> Void
    @ObservedObject private var custom = Customization.shared
    @State private var hovering = false
    /// The Stay Awake options under the name, opened with the coffee button.
    @State private var awakeOptions = CommandLine.arguments.contains("--awake-options")   // the flag is for previews

    /// Editing or typing a new name: the card is not a button (a click must not toggle Low Power).
    private var inert: Bool { editing || custom.renaming == Customization.key(device.name) }

    var body: some View {
        // A tap anywhere toggles Low Power, except on the coffee button and its options (real
        // buttons inside the card, which take their own clicks).
        content
            .onTapGesture { if !inert { onToggleLowPower() } }
            .accessibilityAddTraits(inert ? [] : .isButton)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(hovering && !inert ? Theme.cardHover : Theme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(lowPowerMode ? Theme.lowPower.opacity(0.35) : Theme.cardBorder, lineWidth: 1)
        )
        .onHover { hovering = $0 }
        .help(inert ? "" : lowPowerMode ? "Click to turn off Low Power Mode" : "Click to turn on Low Power Mode")
        .contextMenu {
            Button("Rename…") { Customization.shared.beginRename(device.name) }
            if Customization.shared.isRenamed(device.name) {
                Button("Use Original Name") { Customization.shared.rename(device.name, to: nil) }
            }
        }
    }

    private var content: some View {
        let percent = device.primaryPercent ?? 0
        let numberColor: Color = lowPowerMode ? Theme.lowPower : device.isLow ? Theme.low : Theme.textPrimary
        // A full battery's blue wins over Low Power's yellow.
        let barColor: Color = lowPowerMode && percent < 100 ? Theme.lowPower : Theme.barColor(for: device)

        return VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        NameLabel(reported: device.name)
                        if let note = device.note {
                            Text(note)
                                .font(.system(size: 11))
                                .foregroundColor(Theme.textSecondary)
                        }
                    }
                    Spacer()
                    if !editing {
                        AwakeButton(awake: awake, open: awakeOptions) {
                            withAnimation(.easeOut(duration: 0.15)) { awakeOptions.toggle() }
                        }
                    }
                    LowPowerPill(on: lowPowerMode)
                }

                if awakeOptions && !editing {
                    AwakeOptions(awake: awake)
                }

                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text("\(percent)")
                        .font(.system(size: 58, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundColor(numberColor)
                    Text("%")
                        .font(.system(size: 24, weight: .semibold, design: .rounded))
                        .foregroundColor(Theme.textSecondary)
                    Spacer()
                    if let watts = device.chargingWatts {
                        Text(watts)
                            .font(.system(size: 15, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundColor(Theme.charging)
                    } else if let drain = device.drainWattsText {
                        // On battery: what the Mac is using right now.
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text("using")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(Theme.textSecondary)
                            Text(drain)
                                .font(.system(size: 15, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundColor(Theme.textPrimary)
                        }
                    }
                    if device.isCharging || device.isPluggedIn {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(device.isCharging ? Theme.charging : Theme.textTertiary)
                    }
                }
                .padding(.top, -4)

                LevelBar(percent: percent, color: barColor, height: 5)

                if let error = error ?? awake.error {
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundColor(Theme.low)
                }
            }
            .padding(16)
            .contentShape(Rectangle())
    }
}

/// The small coffee button left of the Low Power pill. Off: just the cup. On: filled, with the
/// time left. A click shows or hides the choices of how long to stay awake.
struct AwakeButton: View {
    @ObservedObject var awake: AwakeController
    let open: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if awake.isBusy {
                    ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 12, height: 12)
                } else {
                    Image(systemName: awake.isOn ? "cup.and.saucer.fill" : "cup.and.saucer")
                }
                if awake.isOn && !awake.isBusy {
                    AwakeCountdown(endsAt: awake.endsAt)
                }
            }
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundColor(awake.isOn ? Theme.background : Theme.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(awake.isOn ? Theme.textPrimary : Theme.glyphBackground))
            .overlay(Capsule().strokeBorder(open && !awake.isOn ? Theme.textSecondary.opacity(0.5) : .clear, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(awake.isOn ? "Stay Awake is on: the Mac keeps running with the lid closed. Click to change or turn off"
                         : "Stay Awake: keep the Mac running, also with the lid closed")
    }
}

/// How long to stay awake: one chip per choice. The lit one is running; clicking it turns it off.
struct AwakeOptions: View {
    @ObservedObject var awake: AwakeController

    var body: some View {
        HStack(spacing: 6) {
            ForEach(AwakeController.Mode.allCases) { mode in
                let selected = awake.isOn && awake.mode == mode
                Button { awake.select(mode) } label: {
                    Text(mode.title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(selected ? Theme.background : Theme.textPrimary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(selected ? Theme.textPrimary : Theme.glyphBackground)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(awake.isBusy)
                .help(selected ? "Turn Stay Awake off" : "Stay awake \(mode == .battery ? "" : "for ")\(mode.spoken)")
            }
        }
    }
}

/// Live time left ("57m"), or "to 3%" in battery mode.
struct AwakeCountdown: View {
    let endsAt: Date?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            Text(label(now: context.date))
                .monospacedDigit()
        }
    }

    /// Short, to leave the Mac's name its room: "3h 12m", "57m", "45s".
    private func label(now: Date) -> String {
        guard let endsAt else { return "to 3%" }
        let left = max(0, Int(endsAt.timeIntervalSince(now)))
        let h = left / 3600, m = (left % 3600) / 60
        if h > 0 { return m > 0 ? "\(h)h \(m)m" : "\(h)h" }
        return m > 0 ? "\(m)m" : "\(left)s"
    }
}

struct LowPowerPill: View {
    let on: Bool

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: on ? "leaf.fill" : "leaf")
            Text("Low Power")
        }
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundColor(on ? Theme.background : Theme.textSecondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(on ? Theme.lowPower : Theme.glyphBackground))
    }
}

struct DeviceRow: View {
    let device: DeviceBattery
    /// Old data: shown in grey so it never reads like a live number.
    var stale: Bool = false
    /// Edit mode: an eye on the left, a drag handle on the right, the name renamable.
    var editing: Bool = false
    /// Hidden (only drawn while editing): dimmed, with a crossed-out eye.
    var hidden: Bool = false

    private var subtitle: String? {
        if let parts = device.partsSummary { return parts }
        if device.isCharging {
            // An old reading's watts would mislead: only while it's fresh.
            if !stale, let watts = device.chargingWatts { return "Charging · \(watts)" }
            return "Charging"
        }
        // On battery: what it's using, only while the reading is fresh.
        if !stale, let drain = device.drainWattsText { return "Using \(drain)" }
        return device.note
    }

    var body: some View {
        let percent = device.primaryPercent ?? 0
        let dim = hidden ? 0.4 : 1
        VStack(spacing: 11) {
            HStack(spacing: 12) {
                if editing {
                    // The eye takes the icon's place, so names keep their room in a narrow panel.
                    Button { Customization.shared.setHidden(device.name, !hidden) } label: {
                        ZStack {
                            Circle().fill(Theme.glyphBackground)
                            Image(systemName: hidden ? "eye.slash" : "eye")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(hidden ? Theme.textTertiary : Theme.textPrimary)
                        }
                        .frame(width: 34, height: 34)
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(hidden ? "Show \(Customization.shared.displayName(device.name))"
                                 : "Hide \(Customization.shared.displayName(device.name))")
                } else {
                    ZStack {
                        Circle().fill(Theme.glyphBackground)
                        Image(systemName: device.kind.symbol)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(Theme.textPrimary)
                    }
                    .frame(width: 34, height: 34)
                }

                VStack(alignment: .leading, spacing: 2) {
                    NameLabel(reported: device.name)
                    if hidden {
                        Text("Hidden")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.textTertiary)
                    } else if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundColor(device.isCharging && !stale ? Theme.charging : Theme.textSecondary)
                            .lineLimit(1)
                    }
                }
                .opacity(hidden ? 0.6 : 1)

                Spacer(minLength: 8)

                HStack(alignment: .firstTextBaseline, spacing: 1) {
                    Text("\(percent)")
                        .font(.system(size: 26, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundColor(stale ? Theme.textSecondary : device.isLow ? Theme.low : Theme.textPrimary)
                    Text("%")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundColor(Theme.textSecondary)
                }
                .opacity(dim)

                if editing {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Theme.textSecondary)
                        .frame(width: 22, height: 30)
                        .help("Drag to move")
                }
            }
            LevelBar(percent: percent, color: stale ? Theme.textTertiary : Theme.barColor(for: device), height: 3)
                .opacity(dim)
        }
        .padding(12)
        .cardBackground()
        .contentShape(Rectangle())
    }
}

struct DeviceSection<Content: View>: View {
    let title: String
    var trailing: String? = nil
    var trailingColor: Color = Theme.textTertiary
    /// Set for a section that folds away with a caret next to its title.
    var collapsed: Binding<Bool>? = nil
    /// Shown on the right while folded ("3 devices").
    var collapsedSummary: Text? = nil
    /// Edit mode: arrows that move the whole section.
    var moveUp: (() -> Void)? = nil
    var moveDown: (() -> Void)? = nil
    @ViewBuilder var content: Content

    private var isCollapsed: Bool { collapsed?.wrappedValue ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let collapsed {
                Button { collapsed.wrappedValue.toggle() } label: {
                    titleRow.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isCollapsed ? "Show \(title)" : "Hide \(title)")
            } else {
                titleRow
            }
            if !isCollapsed {
                VStack(spacing: 8) { content }
            }
        }
    }

    private var titleRow: some View {
        HStack(spacing: 4) {
            Text(title.uppercased())
                .font(.system(size: 10.5, weight: .semibold))
                .tracking(0.8)
                .foregroundColor(Theme.textTertiary)
            if collapsed != nil {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundColor(Theme.textTertiary)
                    .frame(width: 12)
            }
            Spacer()
            if moveUp != nil || moveDown != nil {
                HStack(spacing: 4) {
                    arrow("chevron.up", action: moveUp, help: "Move \(title) up")
                    arrow("chevron.down", action: moveDown, help: "Move \(title) down")
                }
            } else if isCollapsed, let collapsedSummary {
                collapsedSummary
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(Theme.textTertiary)
            } else if let trailing {
                Text(trailing)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(trailingColor)
            }
        }
        .padding(.horizontal, 4)
    }

    private func arrow(_ symbol: String, action: (() -> Void)?, help: String) -> some View {
        Button { action?() } label: {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .bold))
                .frame(width: 20, height: 18)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Theme.glyphBackground))
                .foregroundColor(action == nil ? Theme.textTertiary.opacity(0.5) : Theme.textSecondary)
        }
        .buttonStyle(.plain)
        .disabled(action == nil)
        .help(help)
    }
}

struct PhoneHint: View {
    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().strokeBorder(Theme.textTertiary, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                Image(systemName: DeviceKind.phone.symbol)
                    .font(.system(size: 14))
                    .foregroundColor(Theme.textSecondary)
            }
            .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text("Add your phone")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(Theme.textSecondary)
                Text("Open Batrón on Android · Wi‑Fi or Tailscale")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.textTertiary)
            }
            Spacer()
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.06), lineWidth: 1)
        )
    }
}

// MARK: - Pieces

struct LevelBar: View {
    let percent: Int
    let color: Color
    var height: CGFloat = 3

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track)
                Capsule()
                    .fill(color)
                    .frame(width: max(height, geo.size.width * CGFloat(min(max(percent, 0), 100)) / 100))
            }
        }
        .frame(height: height)
    }
}

struct RefreshGlyph: View {
    let spinning: Bool
    @State private var angle: Double = 0

    var body: some View {
        Image(systemName: "arrow.clockwise")
            .font(.system(size: 12, weight: .semibold))
            .rotationEffect(.degrees(angle))
            .onChange(of: spinning) { isSpinning in
                if isSpinning {
                    withAnimation(.linear(duration: 0.8).repeatForever(autoreverses: false)) { angle = 360 }
                } else {
                    withAnimation(.easeOut(duration: 0.2)) { angle = 0 }
                }
            }
    }
}

struct IconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundColor(Theme.textSecondary)
            .frame(width: 26, height: 26)
            .background(Circle().fill(configuration.isPressed ? Theme.glyphBackground : Theme.card))
            .contentShape(Circle())
    }
}

extension View {
    func cardBackground() -> some View {
        background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Theme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Theme.cardBorder, lineWidth: 1)
        )
    }
}
