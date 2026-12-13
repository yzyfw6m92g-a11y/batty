//go:build windows

package main

// The Razer Viper V3 Pro's battery, read straight from the mouse over HID (no Synapse).
// It's the OpenRazer protocol: a 90-byte feature report, command class 0x07, id 0x80 for the
// battery level (0-255) and 0x84 for charging. Worked out and checked on this PC on 11/17 by
// the standalone tray icon (D:\Claude\razer-battery\RazerBattery.cs).

import (
	"strings"
	"sync"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	hidDLL            = windows.NewLazySystemDLL("hid.dll")
	procHidGetHidGuid = hidDLL.NewProc("HidD_GetHidGuid")
	procHidSetFeature = hidDLL.NewProc("HidD_SetFeature")
	procHidGetFeature = hidDLL.NewProc("HidD_GetFeature")
)

// razerMice are the mice we know how to read: USB vendor 1532 and the product ids.
var razerMice = []struct{ pid, name string }{
	{"00c1", "Razer Viper V3 Pro"}, // on its wireless dongle
	{"00c0", "Razer Viper V3 Pro"}, // on the cable
}

var razerTransactionIDs = []byte{0x1F, 0xFF, 0x3F, 0x9F}

// The last path and transaction id that answered, so a poll is one open and two reports.
var razerCache struct {
	sync.Mutex
	path string
	tid  byte
	last *Device
	at   time.Time
}

// razerKeepLast: a mouse that has gone to sleep keeps its last reading this long, then drops off.
const razerKeepLast = 30 * time.Minute

// readRazer returns the mouse's battery, or nil when none is plugged in or it doesn't answer.
func readRazer() *Device {
	razerCache.Lock()
	defer razerCache.Unlock()

	if razerCache.path != "" {
		if d := razerRead(razerCache.path, razerCache.tid, razerNameFor(razerCache.path)); d != nil {
			razerCache.last, razerCache.at = d, time.Now()
			return d
		}
		razerCache.path = ""
	}
	for _, p := range razerPaths() {
		for _, tid := range razerTransactionIDs {
			if d := razerRead(p, tid, razerNameFor(p)); d != nil {
				razerCache.path, razerCache.tid = p, tid
				razerCache.last, razerCache.at = d, time.Now()
				return d
			}
		}
	}
	if razerCache.last != nil && time.Since(razerCache.at) < razerKeepLast {
		d := *razerCache.last
		return &d
	}
	razerCache.last = nil
	return nil
}

// razerPaths lists the HID interfaces of the known mice, the top-level MI_00 first
// (the &col collections reject the feature report).
func razerPaths() []string {
	var guid windows.GUID
	if procHidGetHidGuid.Find() != nil {
		return nil
	}
	procHidGetHidGuid.Call(uintptr(unsafe.Pointer(&guid)))
	all, err := windows.CM_Get_Device_Interface_List("", &guid, windows.CM_GET_DEVICE_INTERFACE_LIST_PRESENT)
	if err != nil {
		return nil
	}
	var first, rest []string
	for _, p := range all {
		l := strings.ToLower(p)
		if razerNameFor(l) == "" {
			continue
		}
		if strings.Contains(l, "&mi_00#") && !strings.Contains(l, "&col") {
			first = append(first, p)
		} else {
			rest = append(rest, p)
		}
	}
	return append(first, rest...)
}

func razerNameFor(path string) string {
	l := strings.ToLower(path)
	if !strings.Contains(l, "vid_1532") {
		return ""
	}
	for _, m := range razerMice {
		if strings.Contains(l, "pid_"+m.pid) {
			return m.name
		}
	}
	return ""
}

func razerRead(path string, tid byte, name string) *Device {
	h, err := razerOpen(path)
	if err != nil {
		return nil
	}
	defer windows.CloseHandle(h)

	level, ok := razerQuery(h, tid, 0x80)
	if !ok {
		return nil
	}
	charging, _ := razerQuery(h, tid, 0x84)
	percent := int((float64(level)*100)/255 + 0.5)
	if percent > 100 {
		percent = 100
	}
	return &Device{ID: "razer:" + strings.ToLower(name), Name: name, Kind: "mouse", Percent: percent, Charging: charging == 1}
}

func razerOpen(path string) (windows.Handle, error) {
	p, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return 0, err
	}
	share := uint32(windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE)
	h, err := windows.CreateFile(p, windows.GENERIC_READ|windows.GENERIC_WRITE, share, nil, windows.OPEN_EXISTING, 0, 0)
	if err == nil {
		return h, nil
	}
	// Mouse interfaces are kept by Windows; feature reports still work with no access rights.
	return windows.CreateFile(p, 0, share, nil, windows.OPEN_EXISTING, 0, 0)
}

// razerQuery sends one command (class 0x07) and returns argument[1] of the answer.
func razerQuery(h windows.Handle, tid, cmd byte) (byte, bool) {
	var req [91]byte // report id 0 + the 90-byte Razer report
	req[2] = tid
	req[6] = 0x02 // data size
	req[7] = 0x07 // command class
	req[8] = cmd
	var crc byte
	for i := 3; i <= 88; i++ {
		crc ^= req[i]
	}
	req[89] = crc
	if r, _, _ := procHidSetFeature.Call(uintptr(h), uintptr(unsafe.Pointer(&req[0])), uintptr(len(req))); r == 0 {
		return 0, false
	}
	time.Sleep(40 * time.Millisecond)
	for try := 0; try < 8; try++ {
		var resp [91]byte
		if r, _, _ := procHidGetFeature.Call(uintptr(h), uintptr(unsafe.Pointer(&resp[0])), uintptr(len(resp))); r == 0 {
			return 0, false
		}
		switch resp[1] {
		case 0x02: // success
			if resp[7] != 0x07 || resp[8] != cmd {
				return 0, false
			}
			return resp[10], true
		case 0x01: // busy
			time.Sleep(60 * time.Millisecond)
		default: // failed, timed out (mouse asleep) or not supported
			return 0, false
		}
	}
	return 0, false
}
