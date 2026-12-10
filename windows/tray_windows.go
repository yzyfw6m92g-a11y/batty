//go:build windows

package main

import (
	"fyne.io/systray"
)

// winUI is the tray icon plus the panel. Left click opens the panel, right click the menu.
type winUI struct {
	app   *App
	panel *Panel // nil without the WebView2 runtime: then left click opens the menu too

	autostart *systray.MenuItem
	tailscale *systray.MenuItem
}

func setupTray(app *App, panel *Panel) *winUI {
	ui := &winUI{app: app, panel: panel}
	app.ui = ui
	systray.Register(ui.ready, func() {})
	if panel != nil {
		systray.SetOnTapped(panel.Toggle)
	}
	return ui
}

func (ui *winUI) ready() {
	ui.refreshTray()
	if ui.panel != nil {
		open := systray.AddMenuItem("Open Batrón", "Show your batteries")
		go func() {
			for range open.ClickedCh {
				ui.panel.w.Dispatch(ui.panel.Open)
			}
		}()
		systray.AddSeparator()
	}
	ui.autostart = systray.AddMenuItemCheckbox("Start with Windows", "Open Batrón when you sign in", autostartEnabled())
	ui.tailscale = systray.AddMenuItem("Copy Tailscale address", "For phones away from home Wi‑Fi")
	ui.tailscale.Hide()
	systray.AddSeparator()
	quit := systray.AddMenuItem("Quit Batrón", "")
	go func() {
		for {
			select {
			case <-ui.autostart.ClickedCh:
				ui.app.menu("autostart")
			case <-ui.tailscale.ClickedCh:
				ui.app.menu("copy")
			case <-quit.ClickedCh:
				ui.Quit()
				return
			}
		}
	}()
}

func (ui *winUI) refreshTray() {
	percent, charging, hasBattery, known := ui.app.store.TrayLevel()
	_ = hasBattery
	systray.SetIcon(trayIcon(percent, charging, known, lightTaskbar()))
	systray.SetTooltip(ui.app.store.Tooltip())
	if ui.autostart != nil {
		if autostartEnabled() {
			ui.autostart.Check()
		} else {
			ui.autostart.Uncheck()
		}
	}
	if ui.tailscale != nil {
		if ip := ui.app.store.UIState().TailscaleIP; ip != "" {
			ui.tailscale.SetTitle("Copy Tailscale address (" + ip + ")")
			ui.tailscale.Show()
		} else {
			ui.tailscale.Hide()
		}
	}
}

func (ui *winUI) Update() {
	ui.refreshTray()
	if ui.panel != nil {
		ui.panel.push()
	}
}

func (ui *winUI) Resize(width, height int) {
	if ui.panel != nil {
		ui.panel.w.Dispatch(func() { ui.panel.SetSize(width, height) })
	}
}

func (ui *winUI) ClosePanel() {
	if ui.panel != nil {
		ui.panel.w.Dispatch(ui.panel.Close)
	}
}

func (ui *winUI) Quit() {
	ui.app.store.awake.Off()
	systray.Quit()
}
