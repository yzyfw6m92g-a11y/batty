import AppKit
import Combine
import Foundation
import IOKit.ps
import WidgetKit

@MainActor
final class BatteryStore: ObservableObject {
    /// Full automatic refresh interval (power-source changes are also picked up instantly).
    static let autoRefreshInterval: TimeInterval = 15 * 60

    @Published private(set) var mac: DeviceBattery?
    @Published private(set) var macAccessories: [DeviceBattery] = []
    @Published private(set) var phones: [PhoneSnapshot] = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastRefresh: Date?
    @Published private(set) var tailscaleIP: String?
    @Published private(set) var tailscaleName: String?
    /// Public HTTPS address when Tailscale Funnel is set up for BatteryBar.
    @Published private(set) var funnelURL: String?

    /// Set by the app: asks connected phones/tablets to report right now.
    var requestPhoneReports: (() -> Void)?
    let awake = AwakeController()
    let fans = FanController()
    let keyboardLight = KeyboardLight()
    private var fansForward: AnyCancellable?
    private var keyboardForward: AnyCancellable?
    private var awakeForward: AnyCancellable?
    /// Which apps are using the power (sampled in the background; see AppPower.swift).
    let appPower = AppPowerMonitor()
    private var appPowerForward: AnyCancellable?
    private var powerSources: [DeviceBattery] = []
    private var otherSources: [DeviceBattery] = []
    private var timer: Timer?
    private var powerRunLoopSource: CFRunLoopSource?
    private var wakeObserver: NSObjectProtocol?
    private var lowPowerObserver: NSObjectProtocol?

    /// macOS Low Power Mode (the Mac battery card turns yellow while it's on).
    @Published private(set) var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    @Published private(set) var lowPowerError: String?

    init(phones: [PhoneSnapshot]? = nil) {
        self.phones = phones ?? PhoneSnapshot.loadAll()
        awakeForward = awake.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        appPowerForward = appPower.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        fansForward = fans.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        keyboardForward = keyboardLight.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    /// The level the menu bar icon shows: the Mac's own battery, or (on a desktop Mac) the lowest
    /// device that isn't hidden.
    var iconPercent: Int? {
        if let mac { return mac.primaryPercent }
        let custom = Customization.shared
        return (macAccessories + phones.flatMap(\.devices))
            .filter { !custom.isHidden($0.name) }
            .compactMap(\.primaryPercent).min()
    }

    /// Keeps the desktop widget reloading, and repairs it if macOS stops (see WidgetHealth.swift).
    let widgetHealth = WidgetHealth()

    func start() {
        widgetHealth.reload = { [weak self] in self?.reloadWidgetNow() }
        widgetHealth.tidyAtLaunch()
        appPower.start()
        fans.start()
        refreshPowerSources()
        Task { await refresh() }

        let timer = Timer(timeInterval: Self.autoRefreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
        timer.tolerance = 30
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        // Instant updates whenever macOS reports a power-source change
        // (Mac plugged/unplugged, a Bluetooth accessory's level changing, devices connecting).
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let store = Unmanaged<BatteryStore>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor in store.refreshPowerSources() }
        }, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
            powerRunLoopSource = source
        }

        // Headphones connecting show up as a new IOPowerSource (bluetoothd publishes them),
        // so the power-source notification above already covers them. No Bluetooth APIs are
        // used anywhere, so macOS never asks for Bluetooth permission.

        lowPowerObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled }
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.widgetHealth.noteWake()
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                await self?.refresh()
                // The widget missed everything that happened while the Mac slept.
                self?.reloadWidgetNow()
            }
        }
    }

    /// Re-reads every source right now. Used by the refresh button, opening the panel, and the timer.
    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        requestPhoneReports?()   // phones answer within ~1 s; their cards update on arrival
        appPower.sampleIfStale()
        refreshPowerSources()

        let system = await Task.detached(priority: .userInitiated) {
            SystemBattery.ioRegistryDevices() + SystemBattery.bluetoothProfilerDevices()
                + [RazerMouse.device()].compactMap { $0 }   // only at the CalDigit dock
        }.value

        let ip = Tailscale.ipv4()
        tailscaleIP = ip
        tailscaleName = ip == nil ? nil : await Task.detached(priority: .utility) { Tailscale.dnsName() }.value
        funnelURL = ip == nil ? nil : await Task.detached(priority: .utility) { Tailscale.funnelURL() }.value
        otherSources = system

        powerSources = SystemBattery.powerSourceDevices()
        compose()
        awake.refreshState()
        lastRefresh = Date()
    }

    /// Turns macOS Low Power Mode on/off. Needs root: silent once the one-time helper is
    /// set up (… menu), otherwise macOS shows its password / Touch ID prompt.
    func toggleLowPowerMode() {
        let target = lowPowerMode ? 0 : 1
        lowPowerError = nil
        Task.detached {
            let ok = PrivilegedHelper.runAsRoot(["/usr/bin/pmset", "-a", "lowpowermode", "\(target)"])
            await MainActor.run {
                self.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
                if !ok { self.lowPowerError = "Low Power Mode not changed" }
            }
        }
    }

    /// Cheap: only the IOPowerSources read. Runs on every power notification.
    func refreshPowerSources() {
        powerSources = SystemBattery.powerSourceDevices()
        compose()
    }

    private func compose() {
        var merged: [String: DeviceBattery] = [:]
        var order: [String] = []
        for device in powerSources + otherSources {
            let key = device.name.lowercased()
            if var existing = merged[key] {
                existing.absorb(device)
                merged[key] = existing
            } else {
                merged[key] = device
                order.append(key)
            }
        }
        let all = order.compactMap { merged[$0] }
        let macDevice = all.first { $0.id == "ps:internal" }
        let accessories = all
            .filter { $0.id != "ps:internal" }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        if mac != macDevice { mac = macDevice }
        if macAccessories != accessories { macAccessories = accessories }
        reloadWidgetIfChanged()
    }

    private var widgetSignature = ""
    private var widgetReloadPending = false

    /// Nearly out of battery: the one time the widget may lag (see WidgetPolicy).
    private var widgetLimited: Bool {
        WidgetPolicy.isSuperLimited(percent: mac?.primaryPercent,
                                    onBattery: mac.map { !$0.isCharging && !$0.isPluggedIn } ?? false)
    }

    /// Tells the desktop widget to re-read as soon as something it shows has changed: within
    /// seconds, and a burst of changes counts as one reload.
    private func reloadWidgetIfChanged() {
        // Everything the widget draws: names, levels, charging (with its watts, to the nearest 2 W)
        // and which phones are out of date.
        // (Spelled out step by step: older Swift compilers give up on it as one expression.)
        var drawn: [DeviceBattery] = []
        if let mac { drawn.append(mac) }
        drawn += macAccessories
        for phone in phones { drawn += phone.devices }
        var pieces: [String] = []
        for device in drawn {
            let percent: Int = device.primaryPercent ?? -1
            let watts: Int = device.isCharging ? Int((device.watts ?? 0) / 2) : 0
            pieces.append("\(device.name)\(percent)\(device.isCharging)\(watts)")
        }
        var shown: String = pieces.joined(separator: "|")
        for phone in phones { shown += phone.isStale ? "s" : "f" }
        guard shown != widgetSignature else { return }
        widgetSignature = shown
        guard !widgetReloadPending else { return }   // the one already queued reads the latest
        widgetReloadPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + WidgetPolicy.reloadDelay(limited: widgetLimited)) { [weak self] in
            self?.widgetReloadPending = false
            self?.reloadWidgetNow()
        }
    }

    /// Asks WidgetKit to reload the widget now, and watches that it really does.
    func reloadWidgetNow() {
        widgetHealth.willReload()
        WidgetCenter.shared.reloadAllTimelines()
    }

    // MARK: - Phones

    /// Called by the local server with a phone's POST body. Returns the Mac's status as the reply.
    /// `viaTailscale`: the phone reached us over Tailscale, which proves it's one of your
    /// signed-in devices, so it may be given the Funnel secret.
    func handleReport(_ body: Data, viaTailscale: Bool = false) -> Data {
        if let report = try? JSONDecoder().decode(PhoneReport.self, from: body) {
            apply(report)
            reloadWidgetIfChanged()
        }
        return statusJSON(includeSecret: viaTailscale)
    }

    func apply(_ report: PhoneReport, at date: Date = Date()) {
        // Reports come off the network: ignore nonsense instead of showing it.
        let name = String(report.deviceName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        guard !report.deviceId.isEmpty, report.deviceId.count <= 64, !name.isEmpty,
              (0...100).contains(report.battery) else { return }
        let reportedWatts = report.watts.flatMap { (0.05..<250).contains($0) ? $0 : nil }
        // On the charger at 100% with nothing going in: full, not charging.
        let full = DeviceBattery.isFull(charging: report.charging, percent: report.battery, watts: reportedWatts)
        var devices = [DeviceBattery(
            id: "phone:\(report.deviceId)",
            name: name,
            kind: report.kind == "tablet" ? .tablet : .phone,
            parts: [BatteryPart(label: "", percent: report.battery)],
            isCharging: report.charging && !full,
            isPluggedIn: full,
            note: full ? "Fully charged" : nil,
            updatedAt: date,
            // Going in while charging, the drain otherwise.
            watts: full ? nil : reportedWatts
        )]
        for accessory in (report.accessories ?? []).prefix(12)
        where (0...100).contains(accessory.battery) && !accessory.name.isEmpty {
            let accessoryName = String(accessory.name.prefix(60))
            devices.append(DeviceBattery(
                id: "phone:\(report.deviceId):\(accessoryName)",
                name: accessoryName,
                kind: DeviceKind.guess(name: accessory.name),
                parts: [BatteryPart(label: "", percent: accessory.battery)],
                updatedAt: date
            ))
        }

        var updated = phones.filter { $0.deviceId != report.deviceId }
        // Reports come off the network: keep only sensible app figures.
        func clean(_ app: PhoneApp) -> PhoneApp? {
            let appName = String(app.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
            guard !appName.isEmpty, (0...100).contains(app.percent) else { return nil }
            return PhoneApp(name: appName, percent: app.percent,
                            mah: app.mah.flatMap { (0..<200_000).contains($0) ? $0 : nil },
                            watts: app.watts.flatMap { (0..<100).contains($0) ? $0 : nil })
        }
        let apps = (report.apps ?? []).prefix(8).compactMap(clean)
        updated.append(PhoneSnapshot(deviceId: report.deviceId, deviceName: name, receivedAt: date, devices: devices,
                                     apps: apps.isEmpty ? nil : apps, heavy: report.heavy.flatMap(clean)))
        // Keep the eight most recently seen: the list can't grow without bound.
        if updated.count > 8 {
            updated = Array(updated.sorted { $0.receivedAt > $1.receivedAt }.prefix(8))
        }
        updated.sort { $0.deviceName.localizedCaseInsensitiveCompare($1.deviceName) == .orderedAscending }
        phones = updated
        PhoneSnapshot.saveAll(updated)
    }

    func forgetPhones() {
        phones = []
        PhoneSnapshot.saveAll([])
    }

    func statusJSON(includeSecret: Bool = false) -> Data {
        func wire(_ d: DeviceBattery) -> WireDevice {
            WireDevice(name: d.name, kind: d.kind.rawValue, percent: d.primaryPercent ?? 0,
                       charging: d.isCharging, detail: d.partsSummary ?? d.note,
                       watts: d.watts.map { ($0 * 10).rounded() / 10 })
        }
        let devices = ([mac].compactMap { $0 } + macAccessories).map(wire)
        var status = WireStatus(
            macName: SystemBattery.macName,
            updatedAt: Date().timeIntervalSince1970 * 1000,
            devices: devices,
            tailscaleIP: tailscaleIP ?? Tailscale.ipv4(),
            tailscaleName: tailscaleName
        )
        // The secret is only handed out over Tailscale, never to whoever shares a Wi‑Fi.
        if includeSecret, let funnelURL {
            status.remoteURL = funnelURL
            status.remoteToken = RemoteToken.value
        }
        status.phones = phones.map {
            WirePhone(deviceId: $0.deviceId, updatedAt: $0.receivedAt.timeIntervalSince1970 * 1000,
                      devices: $0.devices.map(wire))
        }
        let custom = Customization.shared
        if !custom.names.isEmpty { status.labels = custom.names }
        if !custom.orders.isEmpty { status.orders = custom.orders }
        if !custom.hidden.isEmpty { status.hidden = custom.hidden.sorted() }
        status.android = AndroidRelease.current()
        status.power = powerWire()
        status.widgetRefreshSeconds = WidgetPolicy.fallbackSeconds(limited: widgetLimited)
        return (try? JSONEncoder().encode(status)) ?? Data("{}".utf8)
    }

    /// The Mac's power picture as the phone shows it: the top apps, and the heavy one if any.
    private func powerWire() -> WirePower? {
        let power = appPower.steady
        guard power.available else { return nil }
        func percent(_ fraction: Double?) -> Int? {
            guard let fraction, fraction >= 0.05 else { return nil }
            return Int((fraction * 100).rounded())
        }
        let apps = power.apps.prefix(5).map {
            WireApp(name: $0.name, watts: ($0.watts * 10).rounded() / 10, gpu: percent($0.gpuBusy))
        }
        let heavy = power.heavy.map {
            WireHeavy(name: $0.name, watts: ($0.watts * 10).rounded() / 10, gpu: percent($0.gpuBusy),
                      share: percent($0.drainShare), onBattery: $0.onBattery)
        }
        return WirePower(systemWatts: power.systemWatts.map { ($0 * 10).rounded() / 10 },
                         onBattery: power.onBattery, apps: Array(apps), heavy: heavy)
    }

    // MARK: - Preview data

    static func sample(lowPower: Bool = false, heavy: Bool = true) -> BatteryStore {
        let now = Date()
        let store = BatteryStore(phones: [
            PhoneSnapshot(deviceId: "demo", deviceName: "Pixel 9 Pro", receivedAt: now.addingTimeInterval(-240), devices: [
                DeviceBattery(id: "p1", name: "Pixel 9 Pro", kind: .phone, parts: [BatteryPart(label: "", percent: 72)], watts: 2.1),
                DeviceBattery(id: "p2", name: "Pixel Buds Pro 2", kind: .earbuds, parts: [BatteryPart(label: "", percent: 55)]),
            ], heavy: heavy ? PhoneApp(name: "Maps", percent: 22, mah: 1060, watts: 1.8) : nil),
            PhoneSnapshot(deviceId: "demo-tab", deviceName: "Pixel Tablet", receivedAt: now.addingTimeInterval(-7200), devices: [
                DeviceBattery(id: "t1", name: "Pixel Tablet", kind: .tablet, parts: [BatteryPart(label: "", percent: 41)]),
            ]),
        ])
        store.mac = DeviceBattery(
            id: "ps:internal", name: "Sam's MacBook Pro", kind: .mac,
            parts: [BatteryPart(label: "", percent: 84)], note: "6h 48m remaining",
            watts: heavy ? 19.4 : 8.1
        )
        store.macAccessories = [
            DeviceBattery(id: "a1", name: "Magic Trackpad", kind: .trackpad, parts: [BatteryPart(label: "", percent: 63)]),
            DeviceBattery(id: "a2", name: "MX Anywhere 2S", kind: .mouse, parts: [BatteryPart(label: "", percent: 14)]),
            DeviceBattery(id: "a3", name: "WH-1000XM5", kind: .headphones, parts: [BatteryPart(label: "", percent: 90)]),
        ]
        if CommandLine.arguments.contains("--full") {
            // Previews of a full battery: the Mac on its charger (sky blue), the trackpad off one (deep blue).
            store.mac?.parts = [BatteryPart(label: "", percent: 100)]
            store.mac?.isCharging = false
            store.mac?.isPluggedIn = true
            store.mac?.note = "Fully charged"
            store.mac?.watts = nil
            store.macAccessories[0].parts = [BatteryPart(label: "", percent: 100)]
        }
        store.lastRefresh = now
        store.lowPowerMode = lowPower
        store.appPower.setSnapshot(.sample(heavy: heavy))
        store.appPower.setEnergy(.sample)
        return store
    }
}
