package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Device is one battery: an accessory on this PC, or a phone/tablet and its accessories.
type Device struct {
	ID       string  `json:"id"`
	Name     string  `json:"name"` // as reported
	Kind     string  `json:"kind"`
	Percent  int     `json:"percent"`
	Charging bool    `json:"charging"`
	Watts    float64 `json:"watts,omitempty"` // into its battery while charging
}

// PhoneSnapshot is a phone or tablet's last report.
type PhoneSnapshot struct {
	DeviceID   string    `json:"deviceId"`
	DeviceName string    `json:"deviceName"`
	ReceivedAt time.Time `json:"receivedAt"`
	Devices    []Device  `json:"devices"`
}

// Computer is this PC's own battery.
type Computer struct {
	Name          string
	HasBattery    bool
	Percent       int
	Charging      bool
	PluggedIn     bool
	Watts         float64 // into the battery while charging (0: unknown)
	MinutesLeft   int     // on battery, -1 unknown
	MinutesToFull int     // charging, -1 unknown
	EnergySaver   bool
}

const staleAfter = 40 * time.Minute

// Store holds everything the panel, the tray icon and the phones see.
type Store struct {
	mu sync.Mutex

	dataDir     string
	computer    Computer
	accessories []Device
	phones      []PhoneSnapshot
	custom      Customization
	lastRefresh time.Time
	refreshing  bool
	tailscaleIP string
	power       *PowerReading // desktops: the latest power sample
	energy      *energyLog    // desktops: energy since boot, today, this month
	fanTool     *fanTool      // desktops: the fan app found (nil: none)
	mac         *macBattery   // the Mac's battery, from Batrón on the Mac
	macPoke     chan struct{}

	awake *Awake

	// Called (outside the lock) whenever something visible changed.
	onChange func()
	// Asks waiting phones for a fresh report (GET /wait).
	wakePhones func()
}

func NewStore(dataDir string) *Store {
	s := &Store{dataDir: dataDir, macPoke: make(chan struct{}, 1)}
	_ = os.MkdirAll(dataDir, 0o755)
	s.loadPhones()
	s.custom = loadCustomization(filepath.Join(dataDir, "custom.json"))
	s.awake = NewAwake(s.changed)
	return s
}

func (s *Store) changed() {
	if f := s.onChange; f != nil {
		f()
	}
}

// MARK: - Readings

// RefreshFast re-reads this PC's battery (cheap: one system call).
func (s *Store) RefreshFast() {
	c := readComputer()
	s.mu.Lock()
	// Watts come from the slow read; keep the last value while still charging.
	if c.Charging && c.Watts == 0 {
		c.Watts = s.computer.Watts
	}
	same := c == s.computer
	s.computer = c
	s.mu.Unlock()
	s.awake.CheckBattery(c)
	if !same {
		s.changed()
	}
}

// RefreshForPanel is the panel opening: the phones are always asked for fresh numbers (cheap),
// the Mac too, but the slow read (Bluetooth through WMI, a burst of WmiPrvSE work) only when
// the last one is over 5 minutes old.
func (s *Store) RefreshForPanel() {
	select {
	case s.macPoke <- struct{}{}:
	default:
	}
	s.mu.Lock()
	recent := !s.lastRefresh.IsZero() && time.Since(s.lastRefresh) < 5*time.Minute
	s.mu.Unlock()
	if !recent {
		s.Refresh()
		return
	}
	if f := s.wakePhones; f != nil {
		f()
	}
}

// Refresh re-reads everything, including Bluetooth (a few seconds), and asks phones to report.
func (s *Store) Refresh() {
	s.mu.Lock()
	if s.refreshing {
		s.mu.Unlock()
		return
	}
	s.refreshing = true
	s.mu.Unlock()
	s.changed()
	if f := s.wakePhones; f != nil {
		f()
	}

	c := readComputer()
	watts, accessories := readExtras()
	ip := tailscaleIPv4()

	s.mu.Lock()
	if c.Charging {
		c.Watts = watts
	}
	s.computer = c
	s.accessories = accessories
	s.tailscaleIP = ip
	s.lastRefresh = time.Now()
	s.refreshing = false
	s.mu.Unlock()
	s.awake.CheckBattery(c)
	s.changed()
}

// MARK: - Phones

type phoneReport struct {
	DeviceID    string   `json:"deviceId"`
	DeviceName  string   `json:"deviceName"`
	Kind        string   `json:"kind"`
	Battery     int      `json:"battery"`
	Charging    bool     `json:"charging"`
	Watts       *float64 `json:"watts"`
	Accessories []struct {
		Name    string `json:"name"`
		Battery int    `json:"battery"`
	} `json:"accessories"`
}

// HandleReport applies a phone's POST /report and returns this PC's status as the reply.
func (s *Store) HandleReport(body []byte, viaTailscale bool) []byte {
	var r phoneReport
	if json.Unmarshal(body, &r) == nil {
		s.apply(r, time.Now())
	}
	return s.StatusJSON()
}

func (s *Store) apply(r phoneReport, now time.Time) {
	// Reports come off the network: ignore nonsense instead of showing it.
	name := truncate(strings.TrimSpace(r.DeviceName), 60)
	if r.DeviceID == "" || len(r.DeviceID) > 64 || name == "" || r.Battery < 0 || r.Battery > 100 {
		return
	}
	kind := "phone"
	if r.Kind == "tablet" {
		kind = "tablet"
	}
	main := Device{ID: "phone:" + r.DeviceID, Name: name, Kind: kind, Percent: r.Battery, Charging: r.Charging}
	if r.Charging && r.Watts != nil && *r.Watts > 0.2 && *r.Watts < 250 {
		main.Watts = *r.Watts
	}
	devices := []Device{main}
	for i, a := range r.Accessories {
		if i >= 12 {
			break
		}
		an := truncate(strings.TrimSpace(a.Name), 60)
		if an == "" || a.Battery < 0 || a.Battery > 100 {
			continue
		}
		devices = append(devices, Device{ID: "phone:" + r.DeviceID + ":" + an, Name: an, Kind: guessKind(an), Percent: a.Battery})
	}

	s.mu.Lock()
	updated := make([]PhoneSnapshot, 0, len(s.phones)+1)
	for _, p := range s.phones {
		if p.DeviceID != r.DeviceID {
			updated = append(updated, p)
		}
	}
	updated = append(updated, PhoneSnapshot{DeviceID: r.DeviceID, DeviceName: name, ReceivedAt: now, Devices: devices})
	// Keep the eight most recently seen: the list can't grow without bound.
	if len(updated) > 8 {
		sort.Slice(updated, func(i, j int) bool { return updated[i].ReceivedAt.After(updated[j].ReceivedAt) })
		updated = updated[:8]
	}
	sort.SliceStable(updated, func(i, j int) bool {
		return strings.ToLower(updated[i].DeviceName) < strings.ToLower(updated[j].DeviceName)
	})
	s.phones = updated
	s.savePhonesLocked()
	s.mu.Unlock()
	s.changed()
}

func (s *Store) ForgetPhones() {
	s.mu.Lock()
	s.phones = nil
	s.savePhonesLocked()
	s.mu.Unlock()
	s.changed()
}

func (s *Store) loadPhones() {
	data, err := os.ReadFile(filepath.Join(s.dataDir, "phones.json"))
	if err != nil {
		return
	}
	_ = json.Unmarshal(data, &s.phones)
}

func (s *Store) savePhonesLocked() {
	data, _ := json.MarshalIndent(s.phones, "", "  ")
	writeFileAtomic(filepath.Join(s.dataDir, "phones.json"), data)
}

// MARK: - What phones get back

type wireDevice struct {
	Name     string   `json:"name"`
	Kind     string   `json:"kind"`
	Percent  int      `json:"percent"`
	Charging bool     `json:"charging"`
	Detail   *string  `json:"detail"`
	Watts    *float64 `json:"watts,omitempty"`
}

type wirePhone struct {
	DeviceID  string       `json:"deviceId"`
	UpdatedAt float64      `json:"updatedAt"`
	Devices   []wireDevice `json:"devices"`
}

type wireStatus struct {
	// "macName" for the Mac app's sake: the phones read the computer's name from it.
	MacName       string       `json:"macName"`
	UpdatedAt     float64      `json:"updatedAt"`
	Devices       []wireDevice `json:"devices"`
	TailscaleIP   *string      `json:"tailscaleIP"`
	TailscaleName *string      `json:"tailscaleName"`
	Phones        []wirePhone  `json:"phones"`
}

func wire(d Device) wireDevice {
	w := wireDevice{Name: d.Name, Kind: d.Kind, Percent: d.Percent, Charging: d.Charging}
	if d.Charging && d.Watts > 0 {
		v := float64(int(d.Watts*10+0.5)) / 10
		w.Watts = &v
	}
	return w
}

// StatusJSON is GET /status and the reply to every report: this PC, its accessories, and every
// phone's last report, so each phone can show the others.
func (s *Store) StatusJSON() []byte {
	s.mu.Lock()
	defer s.mu.Unlock()
	st := wireStatus{MacName: s.computer.Name, UpdatedAt: msec(time.Now()), Devices: []wireDevice{}, Phones: []wirePhone{}}
	if st.MacName == "" {
		st.MacName = computerName()
	}
	if c := s.computer; c.HasBattery {
		pc := wire(Device{Name: st.MacName, Kind: "pc", Percent: c.Percent, Charging: c.Charging, Watts: c.Watts})
		note := computerNote(c)
		pc.Detail = &note
		st.Devices = append(st.Devices, pc)
	}
	for _, d := range s.accessories {
		st.Devices = append(st.Devices, wire(d))
	}
	if s.tailscaleIP != "" {
		ip := s.tailscaleIP
		st.TailscaleIP = &ip
	}
	for _, p := range s.phones {
		wp := wirePhone{DeviceID: p.DeviceID, UpdatedAt: msec(p.ReceivedAt), Devices: []wireDevice{}}
		for _, d := range p.Devices {
			wp.Devices = append(wp.Devices, wire(d))
		}
		st.Phones = append(st.Phones, wp)
	}
	data, _ := json.Marshal(st)
	return data
}

// MARK: - Helpers

func msec(t time.Time) float64 { return float64(t.UnixNano()) / 1e6 }

func truncate(s string, n int) string {
	r := []rune(s)
	if len(r) > n {
		return string(r[:n])
	}
	return s
}

func writeFileAtomic(path string, data []byte) {
	tmp := path + ".tmp"
	if os.WriteFile(tmp, data, 0o644) == nil {
		_ = os.Rename(tmp, path)
	}
}

// guessKind picks an icon from a device's name (same rules as the Mac app).
func guessKind(name string) string {
	t := strings.ToLower(name) + " "
	has := func(words ...string) bool {
		for _, w := range words {
			if strings.Contains(t, w) {
				return true
			}
		}
		return false
	}
	switch {
	case has("buds", "airpods", "earbud", "earfun"):
		return "earbuds"
	case has("headphone", "headset", "wh-", "xm4", "xm5", "xm6", "bose", "beats", "qc", "hands-free", "handsfree"):
		return "headphones"
	case has("keyboard", "keys"):
		return "keyboard"
	case has("trackpad", "touchpad"):
		return "trackpad"
	case has("mouse", "mx anywhere", "mx master"):
		return "mouse"
	case has("watch"):
		return "watch"
	case has("controller", "dualsense", "xbox", "gamepad"):
		return "controller"
	case has("speaker", "soundlink", "jbl"):
		return "speaker"
	case has("pen", "stylus"):
		return "pen"
	case has("tablet", "tab ", "ipad"):
		return "tablet"
	case has("phone", "pixel", "galaxy", "oneplus"):
		return "phone"
	}
	return "other"
}

// computerNote is the line under this PC's name: "Charging · 1h 10m to full", "3h 20m left", …
func computerNote(c Computer) string {
	switch {
	case !c.HasBattery:
		return "No battery · on mains power"
	case c.Charging && c.MinutesToFull > 0:
		return "Charging · " + duration(c.MinutesToFull) + " to full"
	case c.Charging:
		return "Charging"
	case c.PluggedIn && c.Percent >= 99:
		return "Fully charged"
	case c.PluggedIn:
		return "Plugged in, not charging"
	case c.MinutesLeft > 0:
		return duration(c.MinutesLeft) + " left"
	}
	return "On battery"
}

func duration(minutes int) string {
	h, m := minutes/60, minutes%60
	switch {
	case h > 0 && m > 0:
		return itoa(h) + "h " + itoa(m) + "m"
	case h > 0:
		return itoa(h) + "h"
	}
	return itoa(m) + "m"
}

func itoa(n int) string { return strconv.Itoa(n) }
