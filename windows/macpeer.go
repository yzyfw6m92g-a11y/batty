package main

// The Mac's battery on the PC: Batrón on a Mac announces itself over mDNS (_batterybar._tcp)
// like this app does, and its GET /status lists the Mac's own battery as kind "mac". The PC
// asks it once a minute; the address found is reused until it stops answering.

import (
	"context"
	"encoding/json"
	"net"
	"net/http"
	"strconv"
	"sync"
	"time"

	"github.com/grandcat/zeroconf"
)

type macBattery struct {
	Name     string    `json:"name"`
	Percent  int       `json:"percent"`
	Charging bool      `json:"charging"`
	Detail   string    `json:"detail"`
	Address  string    `json:"address"`
	At       time.Time `json:"at"`
}

var macClient = &http.Client{Timeout: 3 * time.Second}

// macFrom asks one address ("host:port") for the Mac's battery.
func macFrom(addr string) *macBattery {
	resp, err := macClient.Get("http://" + addr + "/status")
	if err != nil {
		return nil
	}
	defer resp.Body.Close()
	var st struct {
		Devices []struct {
			Name     string  `json:"name"`
			Kind     string  `json:"kind"`
			Percent  int     `json:"percent"`
			Charging bool    `json:"charging"`
			Detail   *string `json:"detail"`
		} `json:"devices"`
		Labels map[string]string `json:"labels"` // names picked on the Mac, by lower-cased reported name
	}
	if resp.StatusCode != 200 || json.NewDecoder(resp.Body).Decode(&st) != nil {
		return nil
	}
	for _, d := range st.Devices {
		if d.Kind == "mac" {
			name := d.Name
			if l := st.Labels[keyOf(d.Name)]; l != "" {
				name = l
			}
			m := &macBattery{Name: name, Percent: d.Percent, Charging: d.Charging, Address: addr, At: time.Now()}
			if d.Detail != nil {
				m.Detail = *d.Detail
			}
			return m
		}
	}
	return nil
}

// findMacBattery tries the last address, then every Batrón announced on the network.
func findMacBattery(last *macBattery) *macBattery {
	if last != nil && last.Address != "" {
		if m := macFrom(last.Address); m != nil {
			return m
		}
	}
	resolver, err := zeroconf.NewResolver(nil)
	if err != nil {
		return macOverTailscale(nil)
	}
	entries := make(chan *zeroconf.ServiceEntry, 16)
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	if resolver.Browse(ctx, serviceType, "local.", entries) != nil {
		return macOverTailscale(nil)
	}
	own := lanIPv4()
	var (
		mu    sync.Mutex
		found *macBattery
		wg    sync.WaitGroup
		tried = map[string]bool{}
	)
	for {
		select {
		case e := <-entries:
			if e == nil {
				continue
			}
			for _, ip := range e.AddrIPv4 {
				if own != nil && ip.Equal(own) && e.Port == defaultPort {
					continue // this PC
				}
				addr := net.JoinHostPort(ip.String(), strconv.Itoa(e.Port))
				if tried[addr] {
					continue
				}
				tried[addr] = true
				wg.Add(1)
				go func() {
					defer wg.Done()
					if m := macFrom(addr); m != nil {
						mu.Lock()
						if found == nil {
							found = m
						}
						mu.Unlock()
					}
				}()
			}
		case <-ctx.Done():
			wg.Wait()
			if found == nil {
				found = macOverTailscale(tried)
			}
			return found
		}
	}
}

// macOverTailscale asks every online Mac on the tailnet, for when mDNS found nothing.
func macOverTailscale(tried map[string]bool) *macBattery {
	for _, ip := range tailscaleMacs() {
		addr := net.JoinHostPort(ip, strconv.Itoa(defaultPort))
		if tried[addr] {
			continue
		}
		if m := macFrom(addr); m != nil {
			return m
		}
	}
	return nil
}

// macLoop keeps the Mac's battery fresh: once a minute, sooner after the panel opens.
func (a *App) macLoop() {
	var last *macBattery
	for {
		if m := findMacBattery(last); m != nil {
			last = m
			a.store.SetMac(m)
		}
		select {
		case <-time.After(time.Minute):
		case <-a.store.macPoke:
		}
	}
}

// SetMac keeps the Mac's latest battery.
func (s *Store) SetMac(m *macBattery) {
	s.mu.Lock()
	changed := s.mac == nil || s.mac.Percent != m.Percent || s.mac.Charging != m.Charging || s.mac.Name != m.Name
	s.mac = m
	s.mu.Unlock()
	if changed {
		s.changed()
	}
}

// uiMac is the Mac chip on the PC card (a row on a laptop).
type uiMac struct {
	Name     string `json:"name"`
	Percent  int    `json:"percent"`
	Charging bool   `json:"charging"`
	Low      bool   `json:"low"`
	Stale    bool   `json:"stale"`
	Detail   string `json:"detail"`
	Kind     string `json:"kind"`
	Key      string `json:"key"`
	Reported string `json:"reported"`
}

// macUI is nil when the Mac hasn't answered for 2 hours; stale after 10 minutes.
func macUI(m *macBattery, now time.Time) *uiMac {
	if m == nil || now.Sub(m.At) > 2*time.Hour {
		return nil
	}
	return &uiMac{Name: m.Name, Percent: m.Percent, Charging: m.Charging, Low: m.Percent <= 20 && !m.Charging,
		Stale: now.Sub(m.At) > 10*time.Minute, Detail: m.Detail, Kind: "mac", Key: keyOf(m.Name), Reported: m.Name}
}
