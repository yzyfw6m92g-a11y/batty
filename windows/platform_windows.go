//go:build windows

package main

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

var (
	kernel32                    = windows.NewLazySystemDLL("kernel32.dll")
	procGetSystemPowerStatus    = kernel32.NewProc("GetSystemPowerStatus")
	procSetThreadExecutionState = kernel32.NewProc("SetThreadExecutionState")
	procGlobalAlloc             = kernel32.NewProc("GlobalAlloc")
	procGlobalLock              = kernel32.NewProc("GlobalLock")
	procGlobalUnlock            = kernel32.NewProc("GlobalUnlock")

	user32               = windows.NewLazySystemDLL("user32.dll")
	procOpenClipboard    = user32.NewProc("OpenClipboard")
	procCloseClipboard   = user32.NewProc("CloseClipboard")
	procEmptyClipboard   = user32.NewProc("EmptyClipboard")
	procSetClipboardData = user32.NewProc("SetClipboardData")
)

// SYSTEM_POWER_STATUS
type systemPowerStatus struct {
	ACLineStatus        byte
	BatteryFlag         byte
	BatteryLifePercent  byte
	SystemStatusFlag    byte
	BatteryLifeTime     uint32
	BatteryFullLifeTime uint32
}

// readComputer reads this PC's battery: one cheap system call, fine to repeat often.
func readComputer() Computer {
	c := Computer{Name: computerName(), MinutesLeft: -1, MinutesToFull: -1}
	var st systemPowerStatus
	if r, _, _ := procGetSystemPowerStatus.Call(uintptr(unsafe.Pointer(&st))); r == 0 {
		return c
	}
	c.PluggedIn = st.ACLineStatus == 1
	c.EnergySaver = st.SystemStatusFlag == 1
	// 128: no system battery (a desktop). 255: unknown.
	if st.BatteryFlag&128 != 0 || st.BatteryFlag == 255 || st.BatteryLifePercent > 100 {
		return c
	}
	c.HasBattery = true
	c.Percent = int(st.BatteryLifePercent)
	c.Charging = st.BatteryFlag&8 != 0
	if !c.PluggedIn && st.BatteryLifeTime != 0xFFFFFFFF {
		c.MinutesLeft = int(st.BatteryLifeTime / 60)
	}
	return c
}

// The slower readings, in one PowerShell run: the battery's charge rate (WMI BatteryStatus,
// milliwatts) and the battery level Windows keeps for Bluetooth devices (the same number
// Settings → Bluetooth & devices shows). A device's level sits on one of its device nodes;
// the nodes of one device share a container id, and the node starting BTHENUM\DEV_ or
// BTHLE\DEV_ carries its name.
const extrasScript = `
$ErrorActionPreference = 'SilentlyContinue'
$rate = $null
$b = Get-CimInstance -Namespace root/wmi -ClassName BatteryStatus | Where-Object { $_.Charging } | Select-Object -First 1
if ($b) { $rate = [int]$b.ChargeRate }
$battery = '{104EA319-6EE2-4701-BD47-8DDBF425BBE5} 2'
$container = '{8C7ED206-3F8A-4827-B3AB-AE9E1FAEFC6C} 2'
$nodes = Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -like 'BTHENUM\*' -or $_.InstanceId -like 'BTHLE\*' }
$found = @{}
foreach ($n in $nodes) {
  $props = Get-PnpDeviceProperty -InstanceId $n.InstanceId -KeyName $battery, $container
  $level = ($props | Where-Object { $_.KeyName -eq $battery }).Data
  $id = [string]($props | Where-Object { $_.KeyName -eq $container }).Data
  if (-not $id) { $id = $n.InstanceId }
  if (-not $found.ContainsKey($id)) { $found[$id] = @{ name = $null; alt = $null; battery = $null } }
  $e = $found[$id]
  if ($n.InstanceId -match '^(BTHENUM|BTHLE)\\DEV_') { $e.name = $n.FriendlyName } elseif (-not $e.alt) { $e.alt = $n.FriendlyName }
  if ($level -ne $null -and ($e.battery -eq $null -or [int]$level -gt $e.battery)) { $e.battery = [int]$level }
}
$devices = @()
foreach ($e in $found.Values) {
  if ($e.battery -eq $null) { continue }
  $name = $e.name; if (-not $name) { $name = $e.alt }
  if ($name) { $devices += [pscustomobject]@{ name = $name; battery = $e.battery } }
}
[pscustomobject]@{ rate = $rate; devices = @($devices) } | ConvertTo-Json -Compress -Depth 4
`

type extrasResult struct {
	Rate    *int `json:"rate"`
	Devices []struct {
		Name    string `json:"name"`
		Battery int    `json:"battery"`
	} `json:"devices"`
}

func readExtras() (watts float64, accessories []Device) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	out, err := hiddenCommand(ctx, "powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
		"-Command", extrasScript).Output()
	if err == nil {
		watts, accessories = parseExtras(out)
	}
	// A Razer mouse on its dongle isn't a Bluetooth device, so Windows keeps no level for it.
	if m := readRazer(); m != nil {
		accessories = append(accessories, *m)
	}
	return watts, accessories
}

func parseExtras(out []byte) (float64, []Device) {
	var r extrasResult
	if json.Unmarshal([]byte(strings.TrimSpace(string(out))), &r) != nil {
		return 0, nil
	}
	watts := 0.0
	if r.Rate != nil && *r.Rate > 200 && *r.Rate < 250000 {
		watts = float64(*r.Rate) / 1000
	}
	seen := map[string]bool{}
	var devices []Device
	for _, d := range r.Devices {
		name := strings.TrimSpace(d.Name)
		if name == "" || d.Battery < 0 || d.Battery > 100 || seen[keyOf(name)] {
			continue
		}
		seen[keyOf(name)] = true
		devices = append(devices, Device{ID: "bt:" + name, Name: name, Kind: guessKind(name), Percent: d.Battery})
	}
	return watts, devices
}

const (
	esContinuous     = 0x80000000
	esSystemRequired = 0x00000001
)

// setAwake keeps the PC from sleeping (the screen may still turn off). Must stay on one thread.
func setAwake(on bool) {
	flags := uintptr(esContinuous)
	if on {
		flags |= esSystemRequired
	}
	procSetThreadExecutionState.Call(flags)
}

func computerName() string {
	if name, err := os.Hostname(); err == nil && name != "" {
		return name
	}
	return "This PC"
}

// hiddenCommand runs a console program without flashing a window.
func hiddenCommand(ctx context.Context, name string, args ...string) *exec.Cmd {
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.SysProcAttr = hiddenAttr()
	return cmd
}

func hiddenAttr() *syscall.SysProcAttr {
	return &syscall.SysProcAttr{HideWindow: true, CreationFlags: windows.CREATE_NO_WINDOW}
}

// MARK: - Start with Windows

const runKey = `Software\Microsoft\Windows\CurrentVersion\Run`

func autostartEnabled() bool {
	k, err := registry.OpenKey(registry.CURRENT_USER, runKey, registry.QUERY_VALUE)
	if err != nil {
		return false
	}
	defer k.Close()
	_, _, err = k.GetStringValue("Batron")
	return err == nil
}

func setAutostart(on bool) error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	return setAutostartPath(on, exe)
}

// lightTaskbar: the taskbar uses the light theme, so the tray icon must be drawn dark.
func lightTaskbar() bool {
	k, err := registry.OpenKey(registry.CURRENT_USER, `Software\Microsoft\Windows\CurrentVersion\Themes\Personalize`, registry.QUERY_VALUE)
	if err != nil {
		return false
	}
	defer k.Close()
	v, _, err := k.GetIntegerValue("SystemUsesLightTheme")
	return err == nil && v == 1
}

// MARK: - Clipboard

func copyToClipboard(text string) error {
	utf16, err := windows.UTF16FromString(text)
	if err != nil {
		return err
	}
	for i := 0; i < 10; i++ {
		if r, _, _ := procOpenClipboard.Call(0); r != 0 {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	defer procCloseClipboard.Call()
	procEmptyClipboard.Call()
	size := uintptr(len(utf16) * 2)
	mem, _, _ := procGlobalAlloc.Call(0x0002 /* GMEM_MOVEABLE */, size)
	if mem == 0 {
		return syscall.ENOMEM
	}
	p, _, _ := procGlobalLock.Call(mem)
	copy(unsafe.Slice((*uint16)(unsafe.Pointer(p)), len(utf16)), utf16)
	procGlobalUnlock.Call(mem)
	procSetClipboardData.Call(13 /* CF_UNICODETEXT */, mem)
	return nil
}
