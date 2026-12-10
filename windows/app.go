package main

import (
	_ "embed"
	"encoding/json"
	"net"
	"sync"
	"time"
)

// version is set at build time: -ldflags "-X main.version=1.4.0".
var version = "dev"

//go:embed web/panel.html
var panelHTML string

// UI is the panel and tray icon (Windows), or nothing (the browser preview).
type UI interface {
	Update()                  // something changed: redraw the panel and the tray icon
	Resize(width, height int) // the panel's content size, in CSS pixels
	ClosePanel()
	Quit()
}

// App connects the panel's buttons to the store.
type App struct {
	store  *Store
	server *Server
	ui     UI

	updateMu      sync.Mutex
	updatePending bool
}

func NewApp(store *Store, server *Server) *App {
	a := &App{store: store, server: server}
	store.onChange = a.scheduleUpdate
	if server != nil {
		store.wakePhones = server.WakePhones
	}
	return a
}

// scheduleUpdate coalesces bursts of changes into one redraw.
func (a *App) scheduleUpdate() {
	a.updateMu.Lock()
	if a.updatePending {
		a.updateMu.Unlock()
		return
	}
	a.updatePending = true
	a.updateMu.Unlock()
	time.AfterFunc(60*time.Millisecond, func() {
		a.updateMu.Lock()
		a.updatePending = false
		a.updateMu.Unlock()
		if a.ui != nil {
			a.ui.Update()
		}
	})
}

func (a *App) StateJSON() string {
	data, _ := json.Marshal(a.store.UIState())
	return string(data)
}

// Handle runs a panel action ("rename", "hide", …) and returns JSON for the page.
func (a *App) Handle(action, payload string) string {
	var p struct {
		Reported  string   `json:"reported"`
		Name      string   `json:"name"`
		Hidden    bool     `json:"hidden"`
		List      string   `json:"list"`
		Keys      []string `json:"keys"`
		Collapsed bool     `json:"collapsed"`
		Mode      string   `json:"mode"`
		Item      string   `json:"item"`
		Width     int      `json:"width"`
		Height    int      `json:"height"`
	}
	_ = json.Unmarshal([]byte(payload), &p)
	switch action {
	case "state":
		return a.StateJSON()
	case "refresh":
		go a.store.Refresh()
	case "rename":
		a.store.Rename(p.Reported, p.Name)
	case "hide":
		a.store.SetHidden(p.Reported, p.Hidden)
	case "order":
		if p.List != "" {
			a.store.SetOrder(p.List, p.Keys)
		}
	case "pin":
		a.store.TogglePin()
	case "collapse":
		a.store.SetCollapsed(p.Collapsed)
	case "awake":
		a.store.awake.Select(p.Mode)
	case "resize":
		if a.ui != nil && p.Height > 0 {
			a.ui.Resize(p.Width, p.Height)
		}
	case "close":
		if a.ui != nil {
			a.ui.ClosePanel()
		}
	case "menu":
		a.menu(p.Item)
	}
	return "{}"
}

func (a *App) menu(item string) {
	switch item {
	case "autostart":
		_ = setAutostart(!autostartEnabled())
		a.store.changed()
	case "copy":
		if ip := a.store.UIState().TailscaleIP; ip != "" {
			_ = copyToClipboard(ip)
		}
	case "rest":
		a.store.CycleRest()
	case "fans":
		go a.store.OpenFanTool()
	case "forget":
		a.store.ForgetPhones()
	case "quit":
		if a.ui != nil {
			a.ui.Quit()
		}
	}
}

// Run keeps the readings fresh: this PC's battery every 20 s (one cheap call), everything
// (Bluetooth, Tailscale, asking phones to report) every 15 minutes, and the mDNS
// announcement re-made when the PC moves to another network.
func (a *App) Run(port int, advertiseOn bool) {
	go a.store.Refresh()
	go a.powerLoop()
	go a.macLoop()
	go func() {
		fast := time.NewTicker(20 * time.Second)
		full := time.NewTicker(15 * time.Minute)
		network := time.NewTicker(time.Minute)
		var stop func()
		var lastIP net.IP
		readvertise := func() {
			ip := lanIPv4()
			if stop != nil && ip.Equal(lastIP) {
				return
			}
			if stop != nil {
				stop()
				stop = nil
			}
			lastIP = ip
			if s, err := advertise(computerName(), port); err == nil {
				stop = s
			}
		}
		if advertiseOn {
			readvertise()
		}
		for {
			select {
			case <-fast.C:
				a.store.RefreshFast()
			case <-full.C:
				a.store.Refresh()
			case <-network.C:
				if advertiseOn {
					readvertise()
				}
			}
		}
	}()
}
