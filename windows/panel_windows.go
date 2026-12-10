//go:build windows

package main

import (
	"os"
	"path/filepath"
	"sync"
	"time"

	webview2 "github.com/jchv/go-webview2"
	"golang.org/x/sys/windows"
)

// Panel is the popup above the tray icon: the same page as the Mac panel, in a WebView2
// window without a frame or taskbar button. It closes when it loses focus, like the Wi‑Fi or
// volume flyouts.
type Panel struct {
	app  *App
	w    webview2.WebView
	hwnd uintptr

	mu         sync.Mutex
	visible    bool
	widthCSS   int
	heightCSS  int
	closedAt   time.Time
	originalWP uintptr
	// keepOpen: losing focus doesn't close it (the self-test, where focus can't be had). Pinning
	// in the panel does the same for the user.
	keepOpen bool
}

const panelWidthCSS = 340

func newPanel(app *App, dataDir string) *Panel {
	// No white flash while the page loads.
	_ = os.Setenv("WEBVIEW2_DEFAULT_BACKGROUND_COLOR", "FF0A0A0B")
	w := webview2.NewWithOptions(webview2.WebViewOptions{
		AutoFocus: true,
		DataPath:  filepath.Join(dataDir, "WebView2"),
		// 1×1 so the moment it's on screen before being restyled goes unnoticed.
		WindowOptions: webview2.WindowOptions{Title: "Batrón", Width: 1, Height: 1},
	})
	if w == nil {
		return nil // no WebView2 runtime
	}
	p := &Panel{app: app, w: w, hwnd: uintptr(w.Window()), widthCSS: panelWidthCSS, heightCSS: 560}

	setWindowLongPtr(p.hwnd, gwlStyle, wsPopup|wsClipChildren|wsClipSiblings)
	setWindowLongPtr(p.hwnd, gwlExStyle, wsExToolWindow|wsExTopmost)
	procShowWindow.Call(p.hwnd, swHide)
	procSetWindowPos.Call(p.hwnd, 0, 0, 0, 0, 0, swpNoMove|swpNoSize|swpNoZOrder|swpNoActivate|swpFrameChanged)
	roundedDark(p.hwnd)
	p.originalWP = setWindowLongPtr(p.hwnd, gwlpWndProc, windows.NewCallback(p.wndProc))

	_ = w.Bind("batronCall", func(action, payload string) string { return app.Handle(action, payload) })
	w.SetHtml(panelHTML)
	return p
}

func (p *Panel) wndProc(hwnd, msg, wp, lp uintptr) uintptr {
	switch msg {
	case wmClose:
		// Alt+F4 hides the panel; it never ends the app.
		p.Close()
		return 0
	case wmActivate:
		if wp&0xFFFF == waInactive && !p.keepOpen && !p.app.store.Pinned() {
			p.Close()
		}
	case wmDpiChanged:
		defer p.place()
	}
	r, _, _ := procCallWindowProcW.Call(p.originalWP, hwnd, msg, wp, lp)
	return r
}

// Toggle is a click on the tray icon. A click that just took focus away from the panel
// (closing it) must not open it straight back up.
func (p *Panel) Toggle() {
	p.mu.Lock()
	visible, recentlyClosed := p.visible, time.Since(p.closedAt) < 400*time.Millisecond
	p.mu.Unlock()
	if visible {
		p.Close()
	} else if !recentlyClosed {
		p.Open()
	}
}

func (p *Panel) Open() {
	p.mu.Lock()
	p.visible = true
	p.mu.Unlock()
	p.push()
	p.place()
	procSetWindowPos.Call(p.hwnd, hwndTopmost, 0, 0, 0, 0, swpNoMove|swpNoSize|swpShowWindow)
	procSetForegroundWindow.Call(p.hwnd)
	// Opening the panel asks the phones for fresh numbers, like on the Mac.
	go p.app.store.RefreshForPanel()
}

func (p *Panel) Close() {
	p.mu.Lock()
	was := p.visible
	p.visible = false
	if was {
		p.closedAt = time.Now()
	}
	p.mu.Unlock()
	if was {
		procShowWindow.Call(p.hwnd, swHide)
		p.w.Eval("window.onPanelClosed && window.onPanelClosed()")
	}
}

// SetSize follows the page's content size (CSS pixels): wider on a desktop, where the power
// card has the top apps beside it.
func (p *Panel) SetSize(widthCSS, heightCSS int) {
	p.mu.Lock()
	if widthCSS >= 300 && widthCSS <= 1000 {
		p.widthCSS = widthCSS
	}
	p.heightCSS = heightCSS
	visible := p.visible
	p.mu.Unlock()
	if visible {
		p.place()
	}
}

// place sizes the panel and puts it in the corner by the tray: above a bottom taskbar, below a
// top one, beside a side one.
func (p *Panel) place() {
	p.mu.Lock()
	widthCSS, heightCSS := p.widthCSS, p.heightCSS
	p.mu.Unlock()
	scale := dpiScale(p.hwnd)
	work, mon := workArea()
	margin := int32(12 * scale)
	w := int32(float64(widthCSS) * scale)
	h := int32(float64(heightCSS) * scale)
	if max := work.Bottom - work.Top - 2*margin; h > max {
		h = max
	}
	x := work.Right - w - margin
	y := work.Bottom - h - margin
	if work.Top > mon.Top {
		y = work.Top + margin
	}
	if work.Left > mon.Left {
		x = work.Left + margin
	}
	procSetWindowPos.Call(p.hwnd, hwndTopmost, uintptr(x), uintptr(y), uintptr(w), uintptr(h), swpNoActivate)
}

// push sends the latest state to the page (from any goroutine).
func (p *Panel) push() {
	state := p.app.StateJSON()
	p.w.Dispatch(func() { p.w.Eval("window.render(" + state + ")") })
}
