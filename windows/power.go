package main

// Desktop power: on a PC without a battery the panel's top card shows what the PC is drawing
// instead (CPU and GPU measured, the rest of the system estimated) and, beside it, the apps
// using the most power and the most CPU. Laptops keep the battery card.

import (
	"encoding/json"
	"os"
	"sort"
	"strconv"
	"strings"
	"time"
)

// rawPower is one sample from the platform: what could be measured, and each app's use.
type rawPower struct {
	CPUWatts float64 // processor package
	CPUOK    bool
	GPUWatts float64 // graphics card(s)
	GPUOK    bool
	// Each app's processor time as a share of the whole machine (0–100), and its 3D engine
	// use (percent, summed over its processes). Keyed by the app's name as Windows reports it.
	CPUByApp map[string]float64
	GPUByApp map[string]float64
	// What the sample was read from, for --dump-readings.
	Diag map[string]any
}

// AppPower is one app's share of the PC's power.
type AppPower struct {
	Name  string  `json:"name"`
	CPU   float64 `json:"cpuPercent"` // of the whole machine
	GPU   float64 `json:"gpuPercent"` // 3D engine use
	Watts float64 `json:"watts"`      // estimate: its share of the CPU × CPU W + its share of the GPU × GPU W
}

// PowerReading is what the desktop card draws.
type PowerReading struct {
	At         time.Time  `json:"at"`
	CPUWatts   float64    `json:"cpuWatts"`
	CPUOK      bool       `json:"cpuOK"`
	GPUWatts   float64    `json:"gpuWatts"`
	GPUOK      bool       `json:"gpuOK"`
	RestWatts  float64    `json:"restWatts"` // the user's estimate for everything else
	CPUPercent float64    `json:"cpuPercent"`
	GPUPercent float64    `json:"gpuPercent"`
	Apps       []AppPower `json:"apps"`
}

// Total is CPU + GPU + the rest-of-system estimate.
func (r PowerReading) Total() float64 { return r.CPUWatts + r.GPUWatts + r.RestWatts }

// buildReading groups the sample by app (a name, any case, without "#2" or ".exe") and gives
// each app its share of the measured watts.
func buildReading(raw rawPower, rest float64, at time.Time) PowerReading {
	r := PowerReading{At: at, CPUWatts: raw.CPUWatts, CPUOK: raw.CPUOK, GPUWatts: raw.GPUWatts, GPUOK: raw.GPUOK, RestWatts: rest}
	if !r.CPUOK {
		r.CPUWatts = 0
	}
	if !r.GPUOK {
		r.GPUWatts = 0
	}
	apps := map[string]*AppPower{}
	get := func(name string) *AppPower {
		name = appName(name)
		if name == "" {
			return nil
		}
		k := strings.ToLower(name)
		a := apps[k]
		if a == nil {
			a = &AppPower{Name: name}
			apps[k] = a
		}
		return a
	}
	for n, v := range raw.CPUByApp {
		if a := get(n); a != nil && v > 0 {
			a.CPU += v
		}
	}
	for n, v := range raw.GPUByApp {
		if a := get(n); a != nil && v > 0 {
			a.GPU += v
		}
	}
	var cpuSum, gpuSum float64
	for _, a := range apps {
		cpuSum += a.CPU
		gpuSum += a.GPU
	}
	r.CPUPercent = clamp(cpuSum, 0, 100)
	r.GPUPercent = clamp(gpuSum, 0, 100)
	// An app's share is of the whole chip, not of the busy time: at light load most of the
	// package's watts are the chip idling, and handing those to whichever app happened to be
	// busy would make a browser at 4% look like 80 W. What isn't handed out stays the idle draw.
	for _, a := range apps {
		a.CPU = clamp(a.CPU, 0, 100)
		a.GPU = clamp(a.GPU, 0, 100)
		a.Watts = a.CPU/100*r.CPUWatts + a.GPU/100*r.GPUWatts
		r.Apps = append(r.Apps, *a)
	}
	sort.Slice(r.Apps, func(i, j int) bool { return r.Apps[i].Watts > r.Apps[j].Watts })
	return r
}

// appName turns a process name into the app's name: "chrome#3" → "chrome", "Code.exe" → "Code".
// The counters' own "_Total" and "Idle" aren't apps.
func appName(name string) string {
	name = strings.TrimSpace(name)
	if i := strings.IndexByte(name, '#'); i >= 0 {
		name = name[:i]
	}
	if strings.HasSuffix(strings.ToLower(name), ".exe") {
		name = name[:len(name)-4]
	}
	switch strings.ToLower(name) {
	case "", "_total", "idle":
		return ""
	}
	return name
}

func clamp(v, lo, hi float64) float64 {
	if v < lo {
		return lo
	}
	if v > hi {
		return hi
	}
	return v
}

// MARK: - The rest-of-system estimate (menu: cycles through these)

var restChoices = []float64{30, 50, 75, 100, 0}

const defaultRest = 50.0

func (c Customization) rest() float64 {
	if c.RestWatts == nil {
		return defaultRest
	}
	return *c.RestWatts
}

func nextRest(current float64) float64 {
	for i, v := range restChoices {
		if v == current {
			return restChoices[(i+1)%len(restChoices)]
		}
	}
	return restChoices[0]
}

// MARK: - What the panel draws

type uiApp struct {
	Name  string  `json:"name"`
	Value string  `json:"value"`
	Share float64 `json:"share"` // 0–1, for the bar
}

type uiPower struct {
	Total     string  `json:"total"`    // "232"
	CPU       *string `json:"cpu"`      // "102 W", nil when it can't be read
	GPU       *string `json:"gpu"`      // "80 W"
	Rest      *string `json:"rest"`     // "50 W", nil when set to none
	CPUShare  float64 `json:"cpuShare"` // of the total, for the split bar
	GPUShare  float64 `json:"gpuShare"`
	RestShare float64 `json:"restShare"`
	CPUUse    int     `json:"cpuUse"` // percent busy
	GPUUse    int     `json:"gpuUse"`
	TopPower  []uiApp `json:"topPower"`
	TopCPU    []uiApp `json:"topCPU"`
}

const topApps = 5

func wholeWatts(w float64) string {
	if w < 9.95 {
		return strconv.FormatFloat(w, 'f', 1, 64) + " W"
	}
	return strconv.Itoa(int(w+0.5)) + " W"
}

func powerUI(r PowerReading) *uiPower {
	total := r.Total()
	u := &uiPower{Total: strconv.Itoa(int(total + 0.5)), CPUUse: int(r.CPUPercent + 0.5), GPUUse: int(r.GPUPercent + 0.5),
		TopPower: []uiApp{}, TopCPU: []uiApp{}}
	if r.CPUOK {
		t := wholeWatts(r.CPUWatts)
		u.CPU = &t
	}
	if r.GPUOK {
		t := wholeWatts(r.GPUWatts)
		u.GPU = &t
	}
	if r.RestWatts > 0 {
		t := wholeWatts(r.RestWatts)
		u.Rest = &t
	}
	if total > 0 {
		u.CPUShare, u.GPUShare, u.RestShare = r.CPUWatts/total, r.GPUWatts/total, r.RestWatts/total
	}

	byPower := append([]AppPower(nil), r.Apps...)
	sort.SliceStable(byPower, func(i, j int) bool { return byPower[i].Watts > byPower[j].Watts })
	for _, a := range byPower {
		if len(u.TopPower) == topApps || a.Watts < 0.05 {
			break
		}
		u.TopPower = append(u.TopPower, uiApp{Name: a.Name, Value: "≈ " + wholeWatts(a.Watts), Share: a.Watts / byPower[0].Watts})
	}
	byCPU := append([]AppPower(nil), r.Apps...)
	sort.SliceStable(byCPU, func(i, j int) bool { return byCPU[i].CPU > byCPU[j].CPU })
	for _, a := range byCPU {
		if len(u.TopCPU) == topApps || a.CPU < 0.05 {
			break
		}
		v := strconv.FormatFloat(a.CPU, 'f', 1, 64) + "%"
		if a.CPU >= 9.95 {
			v = strconv.Itoa(int(a.CPU+0.5)) + "%"
		}
		u.TopCPU = append(u.TopCPU, uiApp{Name: a.Name, Value: v, Share: a.CPU / byCPU[0].CPU})
	}
	return u
}

// powerSampler reads the PC's power; each Sample covers the time since the previous one.
type powerSampler interface {
	Sample() rawPower
}

// MARK: - Store and loop

// SetPower keeps the latest desktop reading (with the user's rest-of-system estimate).
func (s *Store) SetPower(raw rawPower) {
	s.mu.Lock()
	r := buildReading(raw, s.custom.rest(), time.Now())
	s.power = &r
	s.mu.Unlock()
	s.changed()
}

// CycleRest moves the rest-of-system estimate to the next choice.
func (s *Store) CycleRest() {
	s.mu.Lock()
	v := nextRest(s.custom.rest())
	s.custom.RestWatts = &v
	if s.power != nil {
		s.power.RestWatts = v
	}
	s.custom.save()
	s.mu.Unlock()
	s.changed()
}

// powerLoop samples every 2 seconds on a PC without a battery; laptops keep the battery card
// and never start the counters.
func (a *App) powerLoop() {
	if readComputer().HasBattery {
		return
	}
	sampler := newPowerSampler()
	tick := time.NewTicker(powerInterval)
	defer tick.Stop()
	for range tick.C {
		a.store.SetPower(sampler.Sample())
	}
}

const powerInterval = 2 * time.Second

// dumpReadings writes two samples' worth of readings (2 s apart) to path, for checking a PC's
// numbers without its screen: `Batron.exe --dump-readings C:\path\readings.json`.
func dumpReadings(path string, rest float64) error {
	sampler := newPowerSampler()
	sampler.Sample()
	time.Sleep(powerInterval)
	raw := sampler.Sample()
	c := readComputer()
	reading := buildReading(raw, rest, time.Now())
	out := map[string]any{
		"version":    version,
		"hasBattery": c.HasBattery,
		"raw":        raw,
		"reading":    reading,
		"panel":      powerUI(reading),
	}
	data, err := json.MarshalIndent(out, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(path, data, 0o644)
}
