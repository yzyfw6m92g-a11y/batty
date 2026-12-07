//go:build windows

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
	"unsafe"

	"github.com/grandcat/zeroconf"
)

// selftest runs Batron end to end without installing anything, for the release build on
// GitHub's Windows machines: it reads this PC, takes a phone's report over HTTP the way the
// Android app sends it, checks the replies, announces itself over mDNS, draws the tray icon,
// opens the panel and photographs it (normal and edit mode). Results go to outDir.
func selftest(outDir string) int {
	if outDir == "" {
		outDir = "selftest"
	}
	_ = os.MkdirAll(outDir, 0o755)
	results := map[string]any{"version": version}
	failures := []string{}
	check := func(name string, ok bool, detail any) {
		results[name] = map[string]any{"ok": ok, "detail": detail}
		if !ok {
			failures = append(failures, name)
		}
	}

	const port = 47898
	data := filepath.Join(outDir, "data")
	_ = os.RemoveAll(data)
	store := NewStore(data)
	server := NewServer(store, port)
	err := server.Start()
	check("server starts", err == nil, fmt.Sprint(err))
	app := NewApp(store, server)

	// Readings on this machine (GitHub's runners have no battery and no Bluetooth).
	c := readComputer()
	watts, accessories := readExtras()
	results["computer"] = c
	results["extras"] = map[string]any{"watts": watts, "accessories": accessories}

	base := "http://127.0.0.1:" + strconv.Itoa(port)
	post := func(body string) (wireStatus, error) {
		var st wireStatus
		resp, err := http.Post(base+"/report", "application/json", strings.NewReader(body))
		if err != nil {
			return st, err
		}
		defer resp.Body.Close()
		raw, _ := io.ReadAll(resp.Body)
		return st, json.Unmarshal(raw, &st)
	}
	st, err := post(`{"deviceId":"selftest-phone","deviceName":"Test Phone","kind":"phone","battery":57,"charging":true,"watts":18.4,"accessories":[{"name":"Galaxy Buds2 Pro","battery":40}]}`)
	phoneOK := err == nil && st.MacName != "" && len(st.Phones) == 1 && len(st.Phones[0].Devices) == 2 &&
		st.Phones[0].Devices[0].Watts != nil && *st.Phones[0].Devices[0].Watts == 18.4
	check("phone report", phoneOK, st)
	st, err = post(`{"deviceId":"selftest-tablet","deviceName":"Test Tablet","kind":"tablet","battery":12,"charging":false}`)
	check("tablet report", err == nil && len(st.Phones) == 2, len(st.Phones))
	_, err = post(`{"deviceId":"","deviceName":"","battery":500}`)
	check("nonsense ignored", err == nil && len(store.UIState().Sections) == 2, len(store.UIState().Sections))

	resp, err := http.Get(base + "/status")
	statusOK := err == nil && resp.StatusCode == 200
	if resp != nil {
		resp.Body.Close()
	}
	check("status", statusOK, fmt.Sprint(err))

	// A phone holding /wait gets "report now" when the panel asks for fresh numbers.
	woke := make(chan string, 1)
	go func() {
		r, err := http.Get(base + "/wait?hold=60")
		if err != nil {
			woke <- err.Error()
			return
		}
		defer r.Body.Close()
		b, _ := io.ReadAll(r.Body)
		woke <- string(b)
	}()
	time.Sleep(500 * time.Millisecond)
	server.WakePhones()
	select {
	case body := <-woke:
		check("wake phones", strings.Contains(body, `"report":true`), body)
	case <-time.After(5 * time.Second):
		check("wake phones", false, "no answer")
	}

	// mDNS: announce, then look for ourselves. Multicast may be blocked on the runner, so a
	// miss is recorded but doesn't fail the run.
	stop, err := advertise("Batron Selftest", port)
	check("mdns announce", err == nil, fmt.Sprint(err))
	results["mdns seen"] = browseFor("Batron Selftest", 5*time.Second)
	if stop != nil {
		defer stop()
	}

	ico := trayIcon(57, true, true, false)
	_ = os.WriteFile(filepath.Join(outDir, "tray.ico"), ico, 0o644)
	check("tray icon", len(ico) > 1000, len(ico))

	// Some customisation, so the screenshots show it.
	store.Rename("Test Phone", "My Phone")
	store.SetHidden("Galaxy Buds2 Pro", true)

	panel := newPanel(app, data)
	check("webview2", panel != nil, "")
	if panel == nil {
		writeResults(outDir, results, failures)
		return 1
	}
	ui := setupTray(app, panel)
	panel.keepOpen = true // the runner's desktop may not hand us focus
	app.Run(port, false)

	go func() {
		time.Sleep(4 * time.Second)
		panel.w.Dispatch(panel.Open)
		time.Sleep(4 * time.Second)
		check("panel shot", capture(panel.hwnd, filepath.Join(outDir, "panel.png")) == nil, "")
		panel.w.Dispatch(func() { panel.w.Eval(`document.getElementById("edit").click()`) })
		time.Sleep(2 * time.Second)
		check("panel edit shot", capture(panel.hwnd, filepath.Join(outDir, "panel-edit.png")) == nil, "")
		results["ui state"] = store.UIState()
		writeResults(outDir, results, failures)
		ui.Quit()
	}()
	go func() { // never hang the build
		time.Sleep(90 * time.Second)
		writeResults(outDir, results, append(failures, "timeout"))
		os.Exit(2)
	}()
	panel.w.Run()
	if len(failures) > 0 {
		return 1
	}
	return 0
}

func writeResults(outDir string, results map[string]any, failures []string) {
	results["failures"] = failures
	data, _ := json.MarshalIndent(results, "", "  ")
	_ = os.WriteFile(filepath.Join(outDir, "results.json"), data, 0o644)
}

func browseFor(instance string, wait time.Duration) bool {
	resolver, err := zeroconf.NewResolver(nil)
	if err != nil {
		return false
	}
	entries := make(chan *zeroconf.ServiceEntry, 8)
	ctx, cancel := context.WithTimeout(context.Background(), wait)
	defer cancel()
	if resolver.Browse(ctx, serviceType, "local.", entries) != nil {
		return false
	}
	for {
		select {
		case e := <-entries:
			if e != nil && strings.Contains(e.Instance, instance) {
				return true
			}
		case <-ctx.Done():
			return false
		}
	}
}

// capture photographs a window's area of the screen as a PNG (through .NET, like muny's
// release build does).
func capture(hwnd uintptr, path string) error {
	var r rect32
	procGetWindowRect.Call(hwnd, uintptr(unsafe.Pointer(&r)))
	script := fmt.Sprintf(`Add-Type -AssemblyName System.Drawing
$b = New-Object System.Drawing.Bitmap %d, %d
$g = [System.Drawing.Graphics]::FromImage($b)
$g.CopyFromScreen(%d, %d, 0, 0, $b.Size)
$b.Save('%s', [System.Drawing.Imaging.ImageFormat]::Png)`, r.Right-r.Left, r.Bottom-r.Top, r.Left, r.Top, strings.ReplaceAll(path, "'", "''"))
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	var stderr bytes.Buffer
	cmd := hiddenCommand(ctx, "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", script)
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("%v: %s", err, stderr.String())
	}
	return nil
}
