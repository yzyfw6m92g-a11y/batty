import FanCore
import AppKit
import ServiceManagement
import SwiftUI

/// The app was called Batty until 1.6. Its folders move to the new name once, so the Android build
/// it hands out and its log carry on where they were. (Settings are kept under the app's
/// identifier, which didn't change.)
enum FormerName {
    static func carryOver() {
        let files = FileManager.default
        let library = files.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        for (old, new) in [("Application Support/Batty", "Application Support/Batron"), ("Logs/Batty", "Logs/Batron")] {
            let from = library.appendingPathComponent(old), to = library.appendingPathComponent(new)
            guard files.fileExists(atPath: from.path), !files.fileExists(atPath: to.path) else { continue }
            try? files.moveItem(at: from, to: to)
        }
        for (old, new) in [("Application Support/Batron/Android/Batty-android.apk", "Application Support/Batron/Android/Batron-android.apk"),
                           ("Logs/Batron/Batty.log", "Logs/Batron/Batron.log")] {
            let from = library.appendingPathComponent(old), to = library.appendingPathComponent(new)
            guard files.fileExists(atPath: from.path), !files.fileExists(atPath: to.path) else { continue }
            try? files.moveItem(at: from, to: to)
        }
        // "Open at Login" remembers where the app was: point it at the renamed copy, once.
        let key = "formerName.loginItemMoved"
        if !UserDefaults.standard.bool(forKey: key), Bundle.main.bundlePath.hasSuffix("/Batron.app") {
            UserDefaults.standard.set(true, forKey: key)
            if SMAppService.mainApp.status == .enabled {
                try? SMAppService.mainApp.unregister()
                try? SMAppService.mainApp.register()
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = BatteryStore()
    private let server = PhoneServer()
    /// Behind Tailscale Funnel: lets phones report from anywhere, even with their VPN off.
    private let remoteServer = PhoneServer(remoteToken: RemoteToken.value)
    private var status: StatusController?

    /// Quitting gives the fans back to macOS.
    func applicationWillTerminate(_ notification: Notification) {
        store.fans.releaseForQuit()
        store.appPower.saveEnergy()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        FormerName.carryOver()
        enableLoginItemOnFirstInstall()

        // Phone server first: syncing must never wait on anything else .
        let store = self.store
        let server = self.server
        server.onReport = { body, viaTailscale in MainActor.assumeIsolated { store.handleReport(body, viaTailscale: viaTailscale) } }
        server.onStatus = { MainActor.assumeIsolated { store.statusJSON() } }
        server.onRefresh = { Task { @MainActor in await store.refresh() } }
        server.onWidgetFetch = { MainActor.assumeIsolated { store.widgetHealth.noteFetch() } }
        server.onWidgetReload = { Task { @MainActor in store.reloadWidgetNow() } }
        server.onAPK = { MainActor.assumeIsolated { AndroidRelease.apk() } }
        let remote = self.remoteServer
        remote.onReport = server.onReport
        remote.onAPK = server.onAPK
        store.requestPhoneReports = { server.wakePhones(); remote.wakePhones() }
        server.start()
        remote.start()

        status = StatusController(store: store)
        store.start()
    }

    private func enableLoginItemOnFirstInstall() {
        let key = "didEnableLoginItem"
        guard Bundle.main.bundlePath.hasPrefix("/Applications/"),
              !UserDefaults.standard.bool(forKey: key) else { return }
        if (try? SMAppService.mainApp.register()) != nil {
            UserDefaults.standard.set(true, forKey: key)
        }
    }
}

/// `Batron --render-preview out.png [--live] [--editing]` renders the panel to a PNG and exits.
/// With --live it renders this Mac's real readings instead of sample data; --editing shows edit mode.
@MainActor
func renderPreview(to path: String, live: Bool) async {
    Customization.shared.editing = CommandLine.arguments.contains("--editing")
    let store: BatteryStore
    if live {
        store = BatteryStore()
        await store.refresh()
    } else {
        store = BatteryStore.sample(lowPower: CommandLine.arguments.contains("--lowpower"),
                                    heavy: !CommandLine.arguments.contains("--no-heavy"))
        if CommandLine.arguments.contains("--awake") { store.awake.previewOn(.hour1) }
        if let flag = CommandLine.arguments.first(where: { $0.hasPrefix("--fan-mode=") }),
           let choice = FanController.Choice(rawValue: String(flag.dropFirst("--fan-mode=".count))) { store.fans.preview(choice) }
        store.fans.refresh()
        switch CommandLine.arguments.first(where: { $0.hasPrefix("--keyboard=") }) {
        case "--keyboard=low": store.keyboardLight.preview(.low)
        case "--keyboard=high": store.keyboardLight.preview(.high)
        default: store.keyboardLight.preview(.off)
        }
        try? await Task.sleep(nanoseconds: 700_000_000)
        if let flag = CommandLine.arguments.first(where: { $0.hasPrefix("--fan-temp=") }), let degrees = Double(flag.dropFirst("--fan-temp=".count)) {
            store.fans.preview(.processor, reads: degrees)
            store.fans.preview(.enclosure, reads: degrees - 40)
        }
        if CommandLine.arguments.contains("--fan-working") { store.fans.preview(working: true) }
        if CommandLine.arguments.contains("--fan-idle") { store.fans.preview(working: false) }
        if let flag = CommandLine.arguments.first(where: { $0.hasPrefix("--fan-sensor=") }),
           let sensor = FanSensor(rawValue: String(flag.dropFirst("--fan-sensor=".count))) { store.fans.sensor = sensor }
        if CommandLine.arguments.contains("--expand-apps") { UserDefaults.standard.set(false, forKey: "appsCollapsed") }
    }
    var png: Data?
    if CommandLine.arguments.contains("--appkit") {
        // Through a real NSHostingView, as the menu bar panel draws it (ImageRenderer can't
        // draw drag-and-drop views and paints them yellow).
        let hosting = NSHostingView(rootView: BatteryPanelView(store: store))
        hosting.frame = NSRect(origin: .zero, size: hosting.fittingSize)
        hosting.layoutSubtreeIfNeeded()
        if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            png = rep.representation(using: .png, properties: [:])
        }
    } else {
        let renderer = ImageRenderer(content: BatteryPanelView(store: store))
        renderer.scale = 2
        if let tiff = renderer.nsImage?.tiffRepresentation {
            png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        }
    }
    guard let png else {
        FileHandle.standardError.write(Data("render failed\n".utf8))
        exit(1)
    }
    try? png.write(to: URL(fileURLWithPath: path))
    print("wrote \(path)")
    for device in [store.mac].compactMap({ $0 }) + store.macAccessories {
        print("  \(device.name): \(device.primaryPercent.map { "\($0)%" } ?? "?") [\(device.id)]")
    }
    exit(0)
}

/// `Batron --render-icon out.png`: the menu bar icon at several levels, on light and dark bars.
@MainActor
func renderIcons(to path: String) {
    // (percent, charging, low power, awake)
    let states: [(Int, Bool, Bool, Bool)] = [(84, false, false, false), (62, true, false, false),
        (100, false, false, true), (85, false, false, true), (70, false, false, true), (60, false, false, true),
        (50, false, false, true), (40, false, false, true), (30, false, false, true), (20, false, false, true),
        (10, false, false, true), (3, false, false, true),
        (100, true, false, true), (80, true, false, true), (65, true, false, true), (50, true, false, true), (35, true, false, true), (15, true, false, true),
        (60, false, true, true), (25, false, true, true), (60, true, true, true), (10, true, true, true)]
    let scale: CGFloat = 4, cellW: CGFloat = 40, rowH: CGFloat = 24
    let size = NSSize(width: cellW * CGFloat(states.count) * scale, height: rowH * 2 * scale)
    let canvas = NSImage(size: size)
    canvas.lockFocus()
    for (row, dark) in [false, true].enumerated() {
        let bar = NSRect(x: 0, y: CGFloat(1 - row) * rowH * scale, width: size.width, height: rowH * scale)
        (dark ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
        bar.fill()
        for (i, state) in states.enumerated() {
            let icon = BatteryIcon.image(percent: state.0, charging: state.1, lowPower: state.2, awake: state.3)
            let tinted = NSImage(size: icon.size, flipped: false) { rect in
                if icon.isTemplate {
                    icon.draw(in: rect)
                    (dark ? NSColor.white : NSColor.black).setFill()
                    rect.fill(using: .sourceAtop)
                } else {
                    NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
                        icon.draw(in: rect)
                    }
                }
                return true
            }
            let w = icon.size.width * scale, h = icon.size.height * scale
            let x = (CGFloat(i) * cellW + (cellW - icon.size.width) / 2) * scale
            tinted.draw(in: NSRect(x: x, y: bar.midY - h / 2, width: w, height: h))
        }
    }
    canvas.unlockFocus()
    if let tiff = canvas.tiffRepresentation,
       let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: path))
        print("wrote \(path)")
    }
}

let arguments = CommandLine.arguments
if arguments.contains("--repair-widget") {
    // Re-register this copy of Batron with macOS (the same repair the app does by itself).
    for line in WidgetHealth.reRegister() { print(line) }
    exit(0)
}
if arguments.contains("--selftest-power") {
    exit(PowerSelfTest.run(live: arguments.contains("--live")))
}
if arguments.contains("--time-sweep") {
    // How long one look at every process takes (it runs every 5-15 s).
    _ = PowerScanner.read()
    let started = Date()
    for _ in 0..<20 { _ = PowerScanner.read() }
    print(String(format: "one sweep: %.1f ms", Date().timeIntervalSince(started) / 20 * 1000))
    exit(0)
}
if let index = arguments.firstIndex(of: "--render-icon"), index + 1 < arguments.count {
    MainActor.assumeIsolated { renderIcons(to: arguments[index + 1]) }
    exit(0)
}
if let index = arguments.firstIndex(of: "--render-preview"), index + 1 < arguments.count {
    let path = arguments[index + 1]
    let live = arguments.contains("--live")
    Task { @MainActor in await renderPreview(to: path, live: live) }
    RunLoop.main.run()
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
