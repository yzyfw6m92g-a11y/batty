//go:build windows

package main

// The Fans button opens the fan app ASUS ships for the board, when one is installed: Armoury
// Crate (a Store app) or AI Suite's Fan Xpert. Batrón never writes to the fans itself.

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"time"

	"golang.org/x/sys/windows/registry"
)

type fanTool struct {
	Name   string `json:"name"`
	Target string `json:"target"` // an .exe path, or "shell:AppsFolder\…!App"
}

func (t *fanTool) open() error {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if strings.HasPrefix(t.Target, "shell:") {
		return hiddenCommand(ctx, "explorer.exe", t.Target).Start()
	}
	return hiddenCommand(ctx, t.Target).Start()
}

func findFanTool() *fanTool {
	// Armoury Crate: its package is listed under the user's AppModel repository.
	const packages = `Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\Repository\Packages`
	if k, err := registry.OpenKey(registry.CURRENT_USER, packages, registry.ENUMERATE_SUB_KEYS); err == nil {
		names, _ := k.ReadSubKeyNames(-1)
		k.Close()
		for _, n := range names {
			// "B9ECED6F.ArmouryCrate_6.1.18.0_x64__qmba6cd70vzyy" → family "B9ECED6F.ArmouryCrate_qmba6cd70vzyy"
			if !strings.HasPrefix(strings.ToLower(n), "b9eced6f.armourycrate_") {
				continue
			}
			if i, j := strings.IndexByte(n, '_'), strings.LastIndex(n, "__"); i > 0 && j > i {
				return &fanTool{Name: "Armoury Crate", Target: `shell:AppsFolder\` + n[:i] + "_" + n[j+2:] + "!App"}
			}
		}
	}
	// Desktop programs under the ASUS folders.
	for _, root := range []string{os.Getenv("ProgramFiles"), os.Getenv("ProgramFiles(x86)")} {
		if root == "" {
			continue
		}
		var found *fanTool
		base := filepath.Join(root, "ASUS")
		_ = filepath.WalkDir(base, func(p string, d os.DirEntry, err error) error {
			if err != nil || found != nil {
				return filepath.SkipDir
			}
			if d.IsDir() {
				if strings.Count(strings.TrimPrefix(p, base), string(os.PathSeparator)) > 3 {
					return filepath.SkipDir
				}
				return nil
			}
			n := strings.ToLower(d.Name())
			if !strings.HasSuffix(n, ".exe") || strings.Contains(n, "service") || strings.Contains(n, "uninst") || strings.Contains(n, "update") {
				return nil
			}
			switch {
			case strings.HasPrefix(n, "fanxpert"):
				found = &fanTool{Name: "Fan Xpert", Target: p}
			case n == "aisuite3.exe":
				found = &fanTool{Name: "AI Suite", Target: p}
			case strings.HasPrefix(n, "armourycrate") && !strings.Contains(n, "lite"):
				found = &fanTool{Name: "Armoury Crate", Target: p}
			}
			return nil
		})
		if found != nil {
			return found
		}
	}
	return nil
}

// bootTime is when Windows started: now minus the milliseconds since boot.
func bootTime() time.Time {
	r, _, _ := procGetTickCount64.Call()
	return time.Now().Add(-time.Duration(r) * time.Millisecond).Truncate(time.Second)
}

var procGetTickCount64 = kernel32.NewProc("GetTickCount64")
