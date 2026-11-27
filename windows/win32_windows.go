//go:build windows

package main

import (
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	procSetWindowLongPtrW         = user32.NewProc("SetWindowLongPtrW")
	procCallWindowProcW           = user32.NewProc("CallWindowProcW")
	procShowWindow                = user32.NewProc("ShowWindow")
	procSetWindowPos              = user32.NewProc("SetWindowPos")
	procSetForegroundWindow       = user32.NewProc("SetForegroundWindow")
	procAllowSetForegroundWindow  = user32.NewProc("AllowSetForegroundWindow")
	procGetDpiForWindow           = user32.NewProc("GetDpiForWindow")
	procGetCursorPos              = user32.NewProc("GetCursorPos")
	procMonitorFromPoint          = user32.NewProc("MonitorFromPoint")
	procGetMonitorInfoW           = user32.NewProc("GetMonitorInfoW")
	procSetProcessDpiAwarenessCtx = user32.NewProc("SetProcessDpiAwarenessContext")
	procMessageBoxW               = user32.NewProc("MessageBoxW")
	procGetWindowRect             = user32.NewProc("GetWindowRect")
	procIsWindowVisible           = user32.NewProc("IsWindowVisible")
	dwmapi                        = windows.NewLazySystemDLL("dwmapi.dll")
	procDwmSetWindowAttribute     = dwmapi.NewProc("DwmSetWindowAttribute")
)

const (
	gwlStyle    = ^uintptr(15) // -16
	gwlExStyle  = ^uintptr(19) // -20
	gwlpWndProc = ^uintptr(3)  // -4

	wsPopup        = 0x80000000
	wsClipChildren = 0x02000000
	wsClipSiblings = 0x04000000
	wsExToolWindow = 0x00000080
	wsExTopmost    = 0x00000008

	swHide = 0
	swShow = 5

	swpNoSize       = 0x0001
	swpNoMove       = 0x0002
	swpNoZOrder     = 0x0004
	swpNoActivate   = 0x0010
	swpFrameChanged = 0x0020
	swpShowWindow   = 0x0040
	hwndTopmost     = ^uintptr(0) // -1

	wmClose      = 0x0010
	wmActivate   = 0x0006
	wmDpiChanged = 0x02E0
	waInactive   = 0

	monitorDefaultToNearest = 2
)

type point struct{ X, Y int32 }
type rect32 struct{ Left, Top, Right, Bottom int32 }
type monitorInfo struct {
	Size    uint32
	Monitor rect32
	Work    rect32
	Flags   uint32
}

func setWindowLongPtr(hwnd, index, value uintptr) uintptr {
	r, _, _ := procSetWindowLongPtrW.Call(hwnd, index, value)
	return r
}

func dpiScale(hwnd uintptr) float64 {
	if procGetDpiForWindow.Find() == nil {
		if dpi, _, _ := procGetDpiForWindow.Call(hwnd); dpi > 0 {
			return float64(dpi) / 96
		}
	}
	return 1
}

// workArea is the usable part of the monitor the cursor is on, and the monitor itself (the
// difference says which edge the taskbar is on).
func workArea() (work, monitor rect32) {
	var pt point
	procGetCursorPos.Call(uintptr(unsafe.Pointer(&pt)))
	hmon, _, _ := procMonitorFromPoint.Call(uintptr(*(*int64)(unsafe.Pointer(&pt))), monitorDefaultToNearest)
	mi := monitorInfo{Size: uint32(unsafe.Sizeof(monitorInfo{}))}
	procGetMonitorInfoW.Call(hmon, uintptr(unsafe.Pointer(&mi)))
	return mi.Work, mi.Monitor
}

func messageBox(text, title string, flags uintptr) int {
	t, _ := windows.UTF16PtrFromString(text)
	c, _ := windows.UTF16PtrFromString(title)
	r, _, _ := procMessageBoxW.Call(0, uintptr(unsafe.Pointer(t)), uintptr(unsafe.Pointer(c)), flags)
	return int(r)
}

// perMonitorDPI makes the panel sharp on every display (and sizes in real pixels).
func perMonitorDPI() {
	if procSetProcessDpiAwarenessCtx.Find() == nil {
		procSetProcessDpiAwarenessCtx.Call(^uintptr(3)) // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 (-4)
	}
}

// roundedDark asks Windows 11 for rounded corners and a dark frame (ignored on Windows 10).
func roundedDark(hwnd uintptr) {
	if procDwmSetWindowAttribute.Find() != nil {
		return
	}
	round := uint32(2) // DWMWCP_ROUND
	procDwmSetWindowAttribute.Call(hwnd, 33, uintptr(unsafe.Pointer(&round)), 4)
	dark := uint32(1)
	procDwmSetWindowAttribute.Call(hwnd, 20, uintptr(unsafe.Pointer(&dark)), 4)
	border := uint32(0x00262624) // COLORREF 0x00BBGGRR
	procDwmSetWindowAttribute.Call(hwnd, 34, uintptr(unsafe.Pointer(&border)), 4)
}
