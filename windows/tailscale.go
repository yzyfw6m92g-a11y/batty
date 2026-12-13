package main

import (
	"context"
	"encoding/json"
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

// tailscaleMacs lists the Tailscale addresses of the Macs on this tailnet that are online.
// The Mac's Batrón answers there even when mDNS can't reach it (a Wi-Fi network Windows
// treats as Public blocks the discovery replies, and the Mac may not answer on the LAN).
func tailscaleMacs() []string {
	for _, exe := range tailscaleCandidates() {
		if exe != "tailscale" {
			if _, err := os.Stat(exe); err != nil {
				continue
			}
		} else if _, err := exec.LookPath(exe); err != nil {
			continue
		}
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		out, err := hiddenCommand(ctx, exe, "status", "--json").Output()
		cancel()
		if err != nil {
			continue
		}
		var st struct {
			Peer map[string]struct {
				OS           string   `json:"OS"`
				Online       bool     `json:"Online"`
				TailscaleIPs []string `json:"TailscaleIPs"`
			} `json:"Peer"`
		}
		if json.Unmarshal(out, &st) != nil {
			continue
		}
		var ips []string
		for _, p := range st.Peer {
			if !p.Online || !strings.EqualFold(p.OS, "macOS") {
				continue
			}
			for _, s := range p.TailscaleIPs {
				if ip := net.ParseIP(s); ip != nil && ip.To4() != nil {
					ips = append(ips, ip.String())
				}
			}
		}
		return ips
	}
	return nil
}
