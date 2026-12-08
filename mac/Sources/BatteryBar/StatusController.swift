import AppKit
import Combine
import SwiftUI

/// Borderless panel that drops down from the menu bar icon.
final class BatteryPanel: NSPanel {
    init(contentView: NSView) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 400),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .statusBar
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        self.contentView = contentView
    }

    override var canBecomeKey: Bool { true }
}

@MainActor
final class StatusController: NSObject {
    private let store: BatteryStore
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let hosting: NSHostingView<BatteryPanelView>
    private let panel: BatteryPanel
    private var cancellables = Set<AnyCancellable>()
    private var outsideClickMonitor: Any?
    private var escapeMonitor: Any?
    private var closeObservers: [NSObjectProtocol] = []
    /// When a click outside last closed the panel. If that same click was on our own icon,
    /// the toggle that follows must not open it straight back up.
    private var closedByOutsideClickAt: Date?
    /// What the menu bar button currently shows, so it's only redrawn when something changed.
    private var shownIcon: String?

    init(store: BatteryStore) {
        self.store = store
        hosting = NSHostingView(rootView: BatteryPanelView(store: store))
        panel = BatteryPanel(contentView: hosting)
        super.init()

        // A stable name lets macOS (and menu bar managers like Ice) remember where the icon was placed.
        item.autosaveName = "BatteryBarStatusItem"

        if let button = item.button {
            button.target = self
            button.action = #selector(togglePanel)
            // Mouse down, like every built-in menu bar item. Acting on mouse up meant a press
            // that started on a neighbouring item and ended here opened this panel instead.
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
            button.imagePosition = .imageRight
            button.font = NSFont.menuBarFont(ofSize: 0)
        }
        updateIcon()

        Customization.shared.objectWillChange
            .sink { [weak self] _ in
                DispatchQueue.main.async { Task { @MainActor in self?.resizePanel(reposition: false) } }
            }
            .store(in: &cancellables)

        store.objectWillChange
            .sink { [weak self] _ in
                // objectWillChange fires before the value lands; read it on the next turn.
                DispatchQueue.main.async {
                    Task { @MainActor in
                        self?.updateIcon()
                        self?.resizePanel(reposition: false)
                    }
                }
            }
            .store(in: &cancellables)

        // Settings changed (percentage in the menu bar, the Bluetooth caret): redraw, and fit
        // the panel to its new height once SwiftUI has laid it out.
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    Task { @MainActor in
                        self?.updateIcon()
                        self?.resizePanel(reposition: false)
                    }
                }
            }
            .store(in: &cancellables)
    }

    private func updateIcon() {
        guard let button = item.button else { return }
        let percent = store.iconPercent
        let onPower = store.mac.map { $0.isCharging || $0.isPluggedIn } ?? false
        let showPercentage = UserDefaults.standard.bool(forKey: "showPercentage")
        let title = (showPercentage && percent != nil) ? "\(percent!)% " : ""

        // Redrawing the button makes macOS lay the menu bar item out again. Doing that on every
        // store change (several times a minute) could land in the middle of a click.
        let state = "\(percent ?? -1)|\(onPower)|\(store.lowPowerMode)|\(store.awake.isOn)|\(title)"
        guard state != shownIcon else { return }
        shownIcon = state

        button.image = BatteryIcon.image(percent: percent, charging: onPower, lowPower: store.lowPowerMode, awake: store.awake.isOn)
        button.title = title
        button.setAccessibilityLabel(percent.map { "Battery \($0) percent" } ?? "Batteries")
    }

    @objc private func togglePanel() {
        if panel.isVisible {
            closePanel()
        } else if let closed = closedByOutsideClickAt, Date().timeIntervalSince(closed) < 0.4 {
            // This very click just closed it (seen as an outside click first): leave it closed.
            closedByOutsideClickAt = nil
        } else {
            openPanel()
        }
    }

    private func openPanel() {
        resizePanel(reposition: true)
        panel.orderFrontRegardless()
        panel.makeKey()

        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.panel.isVisible else { return }
                self.closedByOutsideClickAt = Date()
                self.closePanel()
            }
        }

        // Never leave the panel floating over other things: it sits above normal windows on
        // every Space, so anything that takes you elsewhere without a click closes it too.
        let workspace = NSWorkspace.shared.notificationCenter
        let close: (Notification) -> Void = { [weak self] note in
            // The macOS password prompt comes to the front while you're still using the panel.
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.bundleIdentifier == "com.apple.SecurityAgent" || app.processIdentifier == ProcessInfo.processInfo.processIdentifier { return }
            Task { @MainActor in self?.closePanel() }
        }
        closeObservers = [
            NSWorkspace.activeSpaceDidChangeNotification,
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
        ].map { workspace.addObserver(forName: $0, object: nil, queue: .main, using: close) }
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event }   // Esc
            Task { @MainActor in
                // Typing a new name: Esc only cancels that.
                if Customization.shared.renaming != nil {
                    Customization.shared.cancelRename()
                } else {
                    self?.closePanel()
                }
            }
            return nil
        }

        // Every open is a fresh read, and power is sampled faster while it's open.
        store.appPower.setWatching(true)
        store.fans.setWatching(true)
        store.keyboardLight.refresh()   // it may have been changed with the keys since
        Task { await store.refresh() }
    }

    private func closePanel() {
        panel.orderOut(nil)
        store.appPower.setWatching(false)
        store.fans.setWatching(false)
        Customization.shared.endEditing()
        if let monitor = outsideClickMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = escapeMonitor { NSEvent.removeMonitor(monitor) }
        outsideClickMonitor = nil
        escapeMonitor = nil
        closeObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        closeObservers = []
    }

    private func resizePanel(reposition: Bool) {
        guard reposition || panel.isVisible else { return }
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize

        var frame: NSRect
        if reposition, let button = item.button, let window = button.window {
            let buttonRect = window.convertToScreen(button.convert(button.bounds, to: nil))
            var x = buttonRect.midX - size.width / 2
            if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
                x = min(max(x, visible.minX + 8), visible.maxX - size.width - 8)
            }
            let top = buttonRect.minY - 6
            frame = NSRect(x: x, y: top - size.height, width: size.width, height: size.height)
            // Never reach up into the menu bar, whatever the icon's window reports.
            if let screen = window.screen ?? NSScreen.main {
                let limit = screen.visibleFrame.maxY - 2
                if frame.maxY > limit { frame.origin.y = limit - size.height }
            }
        } else {
            let top = panel.frame.maxY
            frame = NSRect(x: panel.frame.minX, y: top - size.height, width: size.width, height: size.height)
        }
        panel.setFrame(frame, display: true)
        panel.invalidateShadow()
    }
}
