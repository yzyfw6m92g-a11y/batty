//go:build !windows

package main

// Stand-ins so the shared code (store, server, panel) can be built and tried on a Mac or Linux
// box: `go run . -preview` serves the panel with sample data.

import (
	"context"
	"os/exec"
	"strings"
	"sync"
)

var sampleComputer = Computer{Name: "Studio Laptop", HasBattery: true, Percent: 84, Charging: true,
	PluggedIn: true, Watts: 21.4, MinutesLeft: -1, MinutesToFull: 48}

func readComputer() Computer { return sampleComputer }

func readExtras() (float64, []Device) {
	return sampleComputer.Watts, []Device{
		{ID: "bt:1", Name: "Surface Arc Mouse", Kind: "mouse", Percent: 63},
		{ID: "bt:2", Name: "MX Keys", Kind: "keyboard", Percent: 14},
		{ID: "bt:3", Name: "WH-1000XM5", Kind: "headphones", Percent: 90},
	}
}

func setAwake(on bool) {}

func computerName() string { return sampleComputer.Name }

func hiddenCommand(ctx context.Context, name string, args ...string) *exec.Cmd {
	return exec.CommandContext(ctx, name, args...)
}

var (
	autostartMu sync.Mutex
	autostartOn = true
)

func autostartEnabled() bool { autostartMu.Lock(); defer autostartMu.Unlock(); return autostartOn }

func setAutostart(on bool) error {
	autostartMu.Lock()
	autostartOn = on
	autostartMu.Unlock()
	return nil
}

func lightTaskbar() bool { return false }

func copyToClipboard(text string) error {
	cmd := exec.Command("pbcopy")
	cmd.Stdin = strings.NewReader(text)
	return cmd.Run()
}
