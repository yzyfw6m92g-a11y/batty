//go:build windows

package main

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

// Batty ships as one .exe. Run from anywhere (Downloads), it installs itself for this user —
// no admin rights — into %LOCALAPPDATA%\Programs\Batty, with a Start menu shortcut, an entry
// in Settings → Apps (to uninstall), and Start with Windows; then it starts from there. Run a
// newer .exe the same way and it replaces the old one.

const uninstallKey = `Software\Microsoft\Windows\CurrentVersion\Uninstall\Batty`

func installDir() string   { return filepath.Join(os.Getenv("LOCALAPPDATA"), "Programs", "Batty") }
func installedExe() string { return filepath.Join(installDir(), "Batty.exe") }
func dataDir() string      { return filepath.Join(os.Getenv("APPDATA"), "Batty") }
func shortcutPath() string {
	return filepath.Join(os.Getenv("APPDATA"), `Microsoft\Windows\Start Menu\Programs\Batty.lnk`)
}

func runningFromInstall() bool {
	exe, err := os.Executable()
	if err != nil {
		return true
	}
	return strings.EqualFold(filepath.Clean(exe), filepath.Clean(installedExe()))
}

// install copies this .exe into place and starts it there. Returns an error to show the user.
func install() error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	_, statErr := os.Stat(installedExe())
	firstInstall := os.IsNotExist(statErr)

	askRunningToQuit()
	if err := os.MkdirAll(installDir(), 0o755); err != nil {
		return err
	}
	var copyErr error
	for i := 0; i < 20; i++ { // the old copy may take a moment to let go of its file
		if copyErr = copyFile(exe, installedExe()); copyErr == nil {
			break
		}
		time.Sleep(250 * time.Millisecond)
	}
	if copyErr != nil {
		return fmt.Errorf("couldn't copy Batty into %s: %w", installDir(), copyErr)
	}
	registerInstall()
	if firstInstall {
		_ = setAutostartPath(true, installedExe())
	} else if autostartEnabled() {
		_ = setAutostartPath(true, installedExe()) // keep the entry pointing at the new copy
	}
	return exec.Command(installedExe(), "--opened").Start()
}

func copyFile(from, to string) error {
	in, err := os.Open(from)
	if err != nil {
		return err
	}
	defer in.Close()
	tmp := to + ".new"
	out, err := os.Create(tmp)
	if err != nil {
		return err
	}
	if _, err := io.Copy(out, in); err != nil {
		out.Close()
		return err
	}
	if err := out.Close(); err != nil {
		return err
	}
	return os.Rename(tmp, to)
}

// askRunningToQuit stops a running Batty (an older version) so its file can be replaced.
func askRunningToQuit() {
	client := http.Client{Timeout: 2 * time.Second}
	resp, err := client.Post(fmt.Sprintf("http://127.0.0.1:%d/quit", defaultPort), "application/json", nil)
	if err != nil {
		return
	}
	resp.Body.Close()
	for i := 0; i < 20; i++ {
		if !otherInstanceRunning() {
			return
		}
		time.Sleep(200 * time.Millisecond)
	}
}

func registerInstall() {
	k, _, err := registry.CreateKey(registry.CURRENT_USER, uninstallKey, registry.SET_VALUE)
	if err == nil {
		exe := installedExe()
		_ = k.SetStringValue("DisplayName", "Batty")
		_ = k.SetStringValue("DisplayVersion", version)
		_ = k.SetStringValue("Publisher", "Batty")
		_ = k.SetStringValue("DisplayIcon", exe)
		_ = k.SetStringValue("InstallLocation", installDir())
		_ = k.SetStringValue("UninstallString", `"`+exe+`" --uninstall`)
		_ = k.SetDWordValue("NoModify", 1)
		_ = k.SetDWordValue("NoRepair", 1)
		if info, err := os.Stat(exe); err == nil {
			_ = k.SetDWordValue("EstimatedSize", uint32(info.Size()/1024))
		}
		k.Close()
	}
	createShortcut(shortcutPath(), installedExe())
}

// createShortcut makes the Start menu entry (through Windows' own shortcut object).
func createShortcut(lnk, target string) {
	q := func(s string) string { return "'" + strings.ReplaceAll(s, "'", "''") + "'" }
	script := "$s = (New-Object -ComObject WScript.Shell).CreateShortcut(" + q(lnk) + "); " +
		"$s.TargetPath = " + q(target) + "; $s.Arguments = '--opened'; $s.Description = 'Batteries at a glance'; $s.Save()"
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	_ = hiddenCommand(ctx, "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", script).Run()
}

func setAutostartPath(on bool, exe string) error {
	k, _, err := registry.CreateKey(registry.CURRENT_USER, runKey, registry.SET_VALUE)
	if err != nil {
		return err
	}
	defer k.Close()
	if !on {
		if err := k.DeleteValue("Batty"); err != nil && err != registry.ErrNotExist {
			return err
		}
		return nil
	}
	return k.SetStringValue("Batty", `"`+exe+`" --background`)
}

// uninstall removes everything install added, then the files themselves once this process
// has exited (a running .exe can't delete itself).
func uninstall() {
	if messageBox("Remove Batty and its settings from this PC?", "Uninstall Batty", 0x24 /* MB_YESNO|MB_ICONQUESTION */) != 6 {
		return
	}
	askRunningToQuit()
	_ = setAutostartPath(false, "")
	_ = registry.DeleteKey(registry.CURRENT_USER, uninstallKey)
	_ = os.Remove(shortcutPath())
	_ = os.RemoveAll(dataDir())
	cmd := exec.Command("cmd.exe", "/c", "ping -n 3 127.0.0.1 >nul & rmdir /s /q \""+installDir()+"\"")
	cmd.SysProcAttr = hiddenAttr()
	_ = cmd.Start()
	messageBox("Batty has been removed.", "Uninstall Batty", 0x40 /* MB_ICONINFORMATION */)
}

// MARK: - One copy at a time

var instanceMutex windows.Handle

// claimSingleInstance returns false when another Batty is already running in this session.
func claimSingleInstance() bool {
	name, _ := windows.UTF16PtrFromString(`Local\BattyTrayApp`)
	h, err := windows.CreateMutex(nil, false, name)
	if err == windows.ERROR_ALREADY_EXISTS {
		if h != 0 {
			windows.CloseHandle(h)
		}
		return false
	}
	instanceMutex = h
	return true
}

func otherInstanceRunning() bool {
	name, _ := windows.UTF16PtrFromString(`Local\BattyTrayApp`)
	h, err := windows.OpenMutex(windows.SYNCHRONIZE, false, name)
	if err != nil {
		return false
	}
	windows.CloseHandle(h)
	return true
}

// showRunning asks the Batty that's already running to open its panel.
func showRunning() {
	procAllowSetForegroundWindow.Call(^uintptr(0)) // ASFW_ANY: it may take focus
	client := http.Client{Timeout: 2 * time.Second}
	if resp, err := client.Post(fmt.Sprintf("http://127.0.0.1:%d/show", defaultPort), "application/json", nil); err == nil {
		resp.Body.Close()
	}
}
