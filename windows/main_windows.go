//go:build windows

package main

import (
	"os"
	"path/filepath"
	"runtime"
	"time"
	"unsafe"
)

var (
	procGetMessageW      = user32.NewProc("GetMessageW")
	procTranslateMessage = user32.NewProc("TranslateMessage")
	procDispatchMessageW = user32.NewProc("DispatchMessageW")
)

func hasArg(name string) bool {
	for _, a := range os.Args[1:] {
		if a == name {
			return true
		}
	}
	return false
}

func argAfter(name string) string {
	for i, a := range os.Args[1:] {
		if a == name && i+2 < len(os.Args) {
			return os.Args[i+2]
		}
	}
	return ""
}

func main() {
	// The panel and the tray icon share this thread's message loop.
	runtime.LockOSThread()
	perMonitorDPI()

	switch {
	case hasArg("--uninstall"):
		uninstall()
		return
	case hasArg("--selftest"):
		os.Exit(selftest(argAfter("--selftest")))
	case hasArg("--dump-readings"):
		if err := dumpReadings(argAfter("--dump-readings"), dataDir(), loadCustomization(filepath.Join(dataDir(), "custom.json")).rest()); err != nil {
			os.Exit(1)
		}
		return
	}

	if !runningFromInstall() && !hasArg("--portable") {
		if err := install(); err != nil {
			messageBox("Batrón couldn't install itself:\n\n"+err.Error(), "Batrón", 0x10)
		}
		return
	}
	if !claimSingleInstance() {
		showRunning()
		return
	}

	store := NewStore(dataDir())
	server := NewServer(store, defaultPort)
	serverErr := server.Start()
	app := NewApp(store, server)
	panel := newPanel(app, dataDir())
	ui := setupTray(app, panel)
	server.onShow = func() {
		if panel != nil {
			panel.w.Dispatch(panel.Open)
		}
	}
	server.onQuit = ui.Quit
	app.Run(defaultPort, serverErr == nil)

	if serverErr != nil {
		go messageBox("Phones and tablets can't sync with this PC: another program is using port 47821.", "Batrón", 0x30)
	}
	if panel == nil {
		go messageBox("Batrón needs the Microsoft Edge WebView2 Runtime to show its panel. "+
			"Get it from microsoft.com/edge/webview2 — until then, right-click the tray icon for the menu.", "Batrón", 0x40)
		messageLoop()
		return
	}
	if !hasArg("--background") {
		// First start, or opened from the Start menu: show the batteries.
		time.AfterFunc(700*time.Millisecond, func() { panel.w.Dispatch(panel.Open) })
	}
	panel.w.Run()
}

func messageLoop() {
	var msg [48]byte // MSG
	for {
		r, _, _ := procGetMessageW.Call(uintptr(unsafe.Pointer(&msg[0])), 0, 0, 0)
		if int32(r) <= 0 {
			return
		}
		procTranslateMessage.Call(uintptr(unsafe.Pointer(&msg[0])))
		procDispatchMessageW.Call(uintptr(unsafe.Pointer(&msg[0])))
	}
}
