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

// tailscaleMacPeers lists the Tailscale addresses of the online macOS machines on the tailnet.
func tailscaleMacPeers() []string {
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
		return macPeersFrom(out)
	}
	return nil
}

func macPeersFrom(statusJSON []byte) []string {
	var st struct {
		Peer map[string]struct {
			OS           string   `json:"OS"`
			Online       bool     `json:"Online"`
			TailscaleIPs []string `json:"TailscaleIPs"`
		} `json:"Peer"`
	}
	if json.Unmarshal(statusJSON, &st) != nil {
		return nil
	}
	var ips []string
	for _, p := range st.Peer {
		if !strings.EqualFold(p.OS, "macOS") || !p.Online {
			continue
		}
		for _, ip := range p.TailscaleIPs {
			if v := net.ParseIP(ip); v != nil && v.To4() != nil && isTailscale(v) {
				ips = append(ips, ip)
				break
			}
		}
	}
	return ips
}

func tailscaleCandidates() []string {
	if runtime.GOOS == "windows" {
		return []string{os.Getenv("ProgramFiles") + `\Tailscale\tailscale.exe`, "tailscale"}
	}
	return []string{"/Applications/Tailscale.app/Contents/MacOS/Tailscale", "tailscale"}
}

