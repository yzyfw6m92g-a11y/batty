package main

import (
	"context"
	"net"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"time"
)

// tailscaleIPv4 is this PC's Tailscale address, which phones use away from home Wi‑Fi (they
// learn it from every status reply). Empty when Tailscale isn't installed or is off.
func tailscaleIPv4() string {
	for _, exe := range tailscaleCandidates() {
		if exe != "tailscale" {
			if _, err := os.Stat(exe); err != nil {
				continue
			}
		} else if _, err := exec.LookPath(exe); err != nil {
			continue
		}
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		out, err := hiddenCommand(ctx, exe, "ip", "-4").Output()
		cancel()
		if err != nil {
			continue
		}
		for _, line := range strings.Fields(string(out)) {
			if ip := net.ParseIP(line); ip != nil && isTailscale(ip) {
				return ip.String()
			}
		}
	}
	return ""
}

func tailscaleCandidates() []string {
	if runtime.GOOS == "windows" {
		return []string{os.Getenv("ProgramFiles") + `\Tailscale\tailscale.exe`, "tailscale"}
	}
	return []string{"/Applications/Tailscale.app/Contents/MacOS/Tailscale", "tailscale"}
}
