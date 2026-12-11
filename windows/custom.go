package main

import (
	"encoding/json"
	"os"
	"sort"
	"strconv"
	"strings"
	"time"
)

// Customization is the names, order and hidden batteries picked in the panel. A battery is
// matched by the name it reports, lower-cased (the same key the Mac and Android apps use), so a
// choice sticks across reconnects.
type Customization struct {
	Names     map[string]string   `json:"names"`
	Orders    map[string][]string `json:"orders"`
	Hidden    []string            `json:"hidden"`
	Collapsed bool                `json:"bluetoothCollapsed"`
	RestWatts *float64            `json:"restWatts,omitempty"` // desktops: the rest-of-system estimate
	Pinned    bool                `json:"pinned,omitempty"`    // the panel stays open and on top
	path      string
}

const (
	listBluetooth = "bluetooth"
	listPhones    = "phones"
)

func phoneList(deviceID string) string { return "phone:" + deviceID }

func keyOf(reported string) string { return strings.ToLower(strings.TrimSpace(reported)) }

func loadCustomization(path string) Customization {
	c := Customization{path: path}
	if data, err := os.ReadFile(path); err == nil {
		_ = json.Unmarshal(data, &c)
	}
	if c.Names == nil {
		c.Names = map[string]string{}
	}
	if c.Orders == nil {
		c.Orders = map[string][]string{}
	}
	return c
}

func (c *Customization) save() {
	data, _ := json.MarshalIndent(c, "", "  ")
	writeFileAtomic(c.path, data)
}

func (c *Customization) displayName(reported string) string {
	if n, ok := c.Names[keyOf(reported)]; ok {
		return n
	}
	return reported
}

func (c *Customization) isHidden(reported string) bool {
	k := keyOf(reported)
	for _, h := range c.Hidden {
		if h == k {
			return true
		}
	}
	return false
}

// sortKeys orders items: the user's order first, anything not placed keeps its position after.
func (c *Customization) sortKeys(list string, keys []string) []int {
	order := c.Orders[list]
	rank := map[string]int{}
	for i, k := range order {
		rank[k] = i
	}
	idx := make([]int, len(keys))
	for i := range idx {
		idx[i] = i
	}
	pos := func(i int) int {
		if r, ok := rank[keys[i]]; ok {
			return r
		}
		return len(order) + i
	}
	sort.SliceStable(idx, func(a, b int) bool { return pos(idx[a]) < pos(idx[b]) })
	return idx
}

// setOrder saves a list's new order. Batteries that aren't around right now (headphones off)
// keep their place next to the one they followed.
func (c *Customization) setOrder(list string, keys []string) {
	result := append([]string{}, keys...)
	contains := func(k string) int {
		for i, r := range result {
			if r == k {
				return i
			}
		}
		return -1
	}
	previous := ""
	for _, k := range c.Orders[list] {
		if contains(k) < 0 {
			at := 0
			if previous != "" {
				if i := contains(previous); i >= 0 {
					at = i + 1
				}
			}
			result = append(result[:at], append([]string{k}, result[at:]...)...)
		}
		previous = k
	}
	c.Orders[list] = result
	c.save()
}

func (c *Customization) rename(reported, name string) {
	k := keyOf(reported)
	name = strings.TrimSpace(name)
	if name == "" || name == reported {
		delete(c.Names, k)
	} else {
		c.Names[k] = truncate(name, 60)
	}
	c.save()
}

func (c *Customization) setHidden(reported string, hide bool) {
	k := keyOf(reported)
	kept := c.Hidden[:0]
	for _, h := range c.Hidden {
		if h != k {
			kept = append(kept, h)
		}
	}
	c.Hidden = kept
	if hide {
		c.Hidden = append(c.Hidden, k)
	}
	c.save()
}

// MARK: - Panel actions

func (s *Store) Rename(reported, name string) {
	s.mu.Lock()
	s.custom.rename(reported, name)
	s.mu.Unlock()
	s.changed()
}

func (s *Store) SetHidden(reported string, hide bool) {
	s.mu.Lock()
	s.custom.setHidden(reported, hide)
	s.mu.Unlock()
	s.changed()
}

func (s *Store) SetOrder(list string, keys []string) {
	s.mu.Lock()
	s.custom.setOrder(list, keys)
	s.mu.Unlock()
	s.changed()
}

func (s *Store) SetCollapsed(collapsed bool) {
	s.mu.Lock()
	s.custom.Collapsed = collapsed
	s.custom.save()
	s.mu.Unlock()
	s.changed()
}

// MARK: - What the panel draws

type uiDevice struct {
	Key      string  `json:"key"`
	Name     string  `json:"name"`
	Reported string  `json:"reported"`
	Kind     string  `json:"kind"`
	Percent  int     `json:"percent"`
	Charging bool    `json:"charging"`
	Low      bool    `json:"low"`
	Full     string  `json:"full"` // "charger" (100% on the charger), "battery" (100% off it) or ""
	Hidden   bool    `json:"hidden"`
	Renamed  bool    `json:"renamed"`
	Watts    *string `json:"watts"`
}

type uiSection struct {
	ID         string     `json:"id"`
	List       string     `json:"list"`
	Title      string     `json:"title"`
	ReceivedAt float64    `json:"receivedAt"`
	Stale      bool       `json:"stale"`
	Devices    []uiDevice `json:"devices"`
}

type uiComputer struct {
	Key         string  `json:"key"`
	Name        string  `json:"name"`
	Reported    string  `json:"reported"`
	Renamed     bool    `json:"renamed"`
	HasBattery  bool    `json:"hasBattery"`
	Percent     int     `json:"percent"`
	Charging    bool    `json:"charging"`
	PluggedIn   bool    `json:"pluggedIn"`
	Low         bool    `json:"low"`
	Full        string  `json:"full"`
	Note        string  `json:"note"`
	Watts       *string `json:"watts"`
	EnergySaver bool    `json:"energySaver"`
}

type uiState struct {
	Computer    uiComputer  `json:"computer"`
	Awake       AwakeState  `json:"awake"`
	Bluetooth   []uiDevice  `json:"bluetooth"`
	Collapsed   bool        `json:"bluetoothCollapsed"`
	Sections    []uiSection `json:"sections"`
	LastRefresh float64     `json:"lastRefresh"`
	Refreshing  bool        `json:"refreshing"`
	TailscaleIP string      `json:"tailscaleIP"`
	Autostart   bool        `json:"autostart"`
	Version     string      `json:"version"`
	Power       *uiPower    `json:"power"` // desktops (no battery) only
	Mac         *uiMac      `json:"mac"`   // the Mac's battery, when Batrón on a Mac answers
	Pinned      bool        `json:"pinned"`
	RestWatts   float64     `json:"restWatts"`
}

func wattsText(w float64) *string {
	if w <= 0 {
		return nil
	}
	t := strconv.FormatFloat(w, 'f', 1, 64) + " W" // "4.5 W"
	if w >= 9.95 {
		t = strconv.Itoa(int(w+0.5)) + " W" // "18 W"
	}
	return &t
}

const fullTrickleWatts = 0.5

// fullState colours a full battery's bar: sky blue on the charger, deep blue off it.
func fullState(percent int, onCharger bool) string {
	switch {
	case percent < 100:
		return ""
	case onCharger:
		return "charger"
	default:
		return "battery"
	}
}

func (s *Store) uiDevice(d Device, stale bool) uiDevice {
	u := uiDevice{
		Key: keyOf(d.Name), Name: s.custom.displayName(d.Name), Reported: d.Name, Kind: d.Kind,
		Percent: d.Percent, Charging: d.Charging, Low: d.Percent <= 20 && !d.Charging,
		Hidden: s.custom.isHidden(d.Name),
	}
	// Android calls a full battery on the charger "charging": with next to nothing going in, it's full.
	if d.Percent >= 100 && d.Charging && d.Watts < fullTrickleWatts {
		u.Charging = false
	}
	u.Full = fullState(d.Percent, d.Charging)
	u.Renamed = u.Name != d.Name
	if d.Charging && !stale {
		u.Watts = wattsText(d.Watts)
	}
	return u
}

// UIState is everything the panel draws, already in the user's order (hidden ones included and
// flagged: the panel leaves them out unless it's editing).
func (s *Store) UIState() uiState {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := time.Now()
	c := s.computer
	name := c.Name
	if name == "" {
		name = computerName()
	}
	st := uiState{
		Computer: uiComputer{
			Key: keyOf(name), Name: s.custom.displayName(name), Reported: name,
			HasBattery: c.HasBattery, Percent: c.Percent, Charging: c.Charging, PluggedIn: c.PluggedIn,
			Low: c.HasBattery && c.Percent <= 20 && !c.Charging, Note: computerNote(c), EnergySaver: c.EnergySaver,
			Full: fullState(c.Percent, c.Charging || c.PluggedIn),
		},
		Awake:       s.awake.State(),
		Collapsed:   s.custom.Collapsed,
		Refreshing:  s.refreshing,
		TailscaleIP: s.tailscaleIP,
		Autostart:   autostartEnabled(),
		Version:     version,
		Bluetooth:   []uiDevice{},
		Sections:    []uiSection{},
	}
	st.Computer.Renamed = st.Computer.Name != name
	st.Mac = macUI(s.mac, now)
	st.Pinned = s.custom.Pinned
	if !c.HasBattery && s.power != nil {
		tool := ""
		if s.fanTool != nil {
			tool = s.fanTool.Name
		}
		st.Power = powerUI(*s.power, s.energy, now.Sub(bootTime()), tool, now)
		st.Computer.Note = "Drawing now"
	}
	st.RestWatts = s.custom.rest()
	if c.Charging {
		st.Computer.Watts = wattsText(c.Watts)
	}
	if !s.lastRefresh.IsZero() {
		st.LastRefresh = msec(s.lastRefresh)
	}

	keys := make([]string, len(s.accessories))
	for i, d := range s.accessories {
		keys[i] = keyOf(d.Name)
	}
	for _, i := range s.custom.sortKeys(listBluetooth, keys) {
		st.Bluetooth = append(st.Bluetooth, s.uiDevice(s.accessories[i], false))
	}

	ids := make([]string, len(s.phones))
	for i, p := range s.phones {
		ids[i] = p.DeviceID
	}
	for _, i := range s.custom.sortKeys(listPhones, ids) {
		p := s.phones[i]
		stale := now.Sub(p.ReceivedAt) > staleAfter
		sec := uiSection{ID: p.DeviceID, List: phoneList(p.DeviceID), Title: "Phone", ReceivedAt: msec(p.ReceivedAt), Stale: stale}
		if len(p.Devices) > 0 && p.Devices[0].Kind == "tablet" {
			sec.Title = "Tablet"
		}
		dk := make([]string, len(p.Devices))
		for j, d := range p.Devices {
			dk[j] = keyOf(d.Name)
		}
		for _, j := range s.custom.sortKeys(sec.List, dk) {
			sec.Devices = append(sec.Devices, s.uiDevice(p.Devices[j], stale))
		}
		st.Sections = append(st.Sections, sec)
	}
	return st
}

// TrayLevel is what the tray icon shows: this PC's battery, or (on a desktop) the lowest
// battery that isn't hidden. ok is false when there's nothing to show.
func (s *Store) TrayLevel() (percent int, charging bool, hasBattery bool, ok bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.computer.HasBattery {
		return s.computer.Percent, s.computer.Charging, true, true
	}
	lowest := 101
	for _, d := range s.accessories {
		if !s.custom.isHidden(d.Name) && d.Percent < lowest {
			lowest = d.Percent
		}
	}
	for _, p := range s.phones {
		for _, d := range p.Devices {
			if !s.custom.isHidden(d.Name) && d.Percent < lowest {
				lowest = d.Percent
			}
		}
	}
	if lowest > 100 {
		return 0, false, false, false
	}
	return lowest, false, false, true
}

// Tooltip is the tray icon's hover text (Windows allows 127 characters).
func (s *Store) Tooltip() string {
	st := s.UIState()
	lines := []string{"Batrón"}
	if st.Computer.HasBattery {
		line := st.Computer.Name + " " + itoa(st.Computer.Percent) + "%"
		if st.Computer.Watts != nil {
			line += " · " + *st.Computer.Watts
		}
		lines = append(lines, line)
	} else if p := st.Power; p != nil {
		lines = append(lines, st.Computer.Name+" ≈ "+p.Total+" W")
	}
	for _, sec := range st.Sections {
		for _, d := range sec.Devices {
			if !d.Hidden {
				lines = append(lines, d.Name+" "+itoa(d.Percent)+"%")
			}
		}
	}
	for _, d := range st.Bluetooth {
		if !d.Hidden {
			lines = append(lines, d.Name+" "+itoa(d.Percent)+"%")
		}
	}
	out := ""
	for _, l := range lines {
		if len(out)+len(l)+1 > 127 {
			break
		}
		if out != "" {
			out += "\n"
		}
		out += l
	}
	return out
}

// Pinned: the panel stays open (and on top) when another window is clicked.
func (s *Store) Pinned() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.custom.Pinned
}

func (s *Store) TogglePin() {
	s.mu.Lock()
	s.custom.Pinned = !s.custom.Pinned
	s.custom.save()
	s.mu.Unlock()
	s.changed()
}
