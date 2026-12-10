package main

// Desktop power: on a PC without a battery the panel's top card shows what the PC is drawing
// (CPU and GPU measured, the rest of the system estimated), the energy used since it started,
// today and this month, temperatures and fans. Laptops keep the battery card.

import (
	"encoding/json"
	"os"
	"strconv"
	"time"
)

// Fan is one fan or pump as a sensor reports it.
type Fan struct {
	Label string  `json:"label"`
	RPM   float64 `json:"rpm"`
	Pump  bool    `json:"pump"`
}

// rawPower is one sample from the platform. Temperatures and fans are nil/empty when they
// can't be read.
type rawPower struct {
	CPUWatts  float64 // processor package
	CPUOK     bool
	GPUWatts  float64 // graphics card(s)
	GPUOK     bool
	CPUBusy   float64 // percent of the whole processor
	GPUTempC  *float64
	GPUFanPct *float64
	CPUTempC  *float64
	Fans      []Fan
	// Where the CPU temperature and fans came from: "shared memory", "registry" or "".
	SensorSource string
	// What the sample was read from, for --dump-readings.
	Diag map[string]any
}

// PowerReading is one sample, grouped and with the user's estimate added.
type PowerReading struct {
	At         time.Time `json:"at"`
	CPUWatts   float64   `json:"cpuWatts"`
	CPUOK      bool      `json:"cpuOK"`
	GPUWatts   float64   `json:"gpuWatts"`
	GPUOK      bool      `json:"gpuOK"`
	RestWatts  float64   `json:"restWatts"` // the user's estimate for everything else
	CPUPercent float64   `json:"cpuPercent"`
	GPUTempC   *float64  `json:"gpuTempC"`
	GPUFanPct  *float64  `json:"gpuFanPercent"`
	CPUTempC   *float64  `json:"cpuTempC"`
	Fans       []Fan     `json:"fans"`
	Sensors    string    `json:"hwinfoSource"`
}

// Total is CPU + GPU + the rest-of-system estimate.
func (r PowerReading) Total() float64 { return r.CPUWatts + r.GPUWatts + r.RestWatts }

// buildReading adds the user's estimate to a sample.
func buildReading(raw rawPower, rest float64, at time.Time) PowerReading {
	r := PowerReading{At: at, CPUWatts: raw.CPUWatts, CPUOK: raw.CPUOK, GPUWatts: raw.GPUWatts, GPUOK: raw.GPUOK,
		RestWatts: rest, CPUPercent: clamp(raw.CPUBusy, 0, 100), GPUTempC: raw.GPUTempC, GPUFanPct: raw.GPUFanPct,
		CPUTempC: raw.CPUTempC, Fans: raw.Fans, Sensors: raw.SensorSource}
	if !r.CPUOK {
		r.CPUWatts = 0
	}
	if !r.GPUOK {
		r.GPUWatts = 0
	}
	if r.Fans == nil {
		r.Fans = []Fan{}
	}
	return r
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

type uiFan struct {
	Label string `json:"label"`
	Value string `json:"value"` // "1,240 RPM"
	Pump  bool   `json:"pump"`
}

type uiPower struct {
	Total     string  `json:"total"` // "232"
	CPU       *string `json:"cpu"`   // "102 W", nil when it can't be read
	GPU       *string `json:"gpu"`
	Rest      *string `json:"rest"` // nil when set to none
	CPUShare  float64 `json:"cpuShare"`
	GPUShare  float64 `json:"gpuShare"`
	RestShare float64 `json:"restShare"`
	CPUUse    int     `json:"cpuUse"` // percent busy
	CPUTemp   *string `json:"cpuTemp"`
	GPUTemp   *string `json:"gpuTemp"`
	GPUFan    *string `json:"gpuFan"`
	Fans      []uiFan `json:"fans"`
	// The hint when the CPU temperature and fans can't be read.
	SensorHint string `json:"sensorHint"`
	FanTool    string `json:"fanTool"` // "Armoury Crate", … ("" hides the Fans button)

	Uptime string `json:"uptime"` // "3d 4h"

	// Energy: "1.24 kWh", "820 Wh".
	BootEnergy  string     `json:"bootEnergy"`
	TodayEnergy string     `json:"todayEnergy"`
	MonthEnergy string     `json:"monthEnergy"`
	PeakW       string     `json:"peak"`    // this boot
	AverageW    string     `json:"average"` // this boot
	Spark       []*float64 `json:"spark"`   // 10-minute average watts over the last 24 h, oldest first
	SparkMax    float64    `json:"sparkMax"`
}

func wholeWatts(w float64) string {
	if w < 9.95 {
		return strconv.FormatFloat(w, 'f', 1, 64) + " W"
	}
	return strconv.Itoa(int(w+0.5)) + " W"
}

func energyText(wh float64) string {
	switch {
	case wh >= 9995:
		return strconv.FormatFloat(wh/1000, 'f', 1, 64) + " kWh"
	case wh >= 1000:
		return strconv.FormatFloat(wh/1000, 'f', 2, 64) + " kWh"
	case wh >= 10:
		return strconv.Itoa(int(wh+0.5)) + " Wh"
	}
	return strconv.FormatFloat(wh, 'f', 1, 64) + " Wh"
}

func durationText(d time.Duration) string {
	m := int(d.Minutes())
	switch {
	case m < 60:
		return strconv.Itoa(m) + "m"
	case m < 24*60:
		return strconv.Itoa(m/60) + "h " + strconv.Itoa(m%60) + "m"
	}
	return strconv.Itoa(m/(24*60)) + "d " + strconv.Itoa(m/60%24) + "h"
}

func degrees(v *float64) *string {
	if v == nil {
		return nil
	}
	t := strconv.Itoa(int(*v+0.5)) + "°C"
	return &t
}

func rpmText(v float64) string {
	n := strconv.Itoa(int(v + 0.5))
	if len(n) > 3 {
		n = n[:len(n)-3] + "," + n[len(n)-3:]
	}
	return n + " RPM"
}

func powerUI(r PowerReading, e *energyLog, uptime time.Duration, fanTool string, now time.Time) *uiPower {
	total := r.Total()
	u := &uiPower{Total: strconv.Itoa(int(total + 0.5)), CPUUse: int(r.CPUPercent + 0.5),
		CPUTemp: degrees(r.CPUTempC), GPUTemp: degrees(r.GPUTempC), FanTool: fanTool,
		Uptime: durationText(uptime), Fans: []uiFan{}, Spark: []*float64{}}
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
	if r.GPUFanPct != nil {
		t := strconv.Itoa(int(*r.GPUFanPct+0.5)) + "%"
		u.GPUFan = &t
	}
	if total > 0 {
		u.CPUShare, u.GPUShare, u.RestShare = r.CPUWatts/total, r.GPUWatts/total, r.RestWatts/total
	}
	for _, f := range r.Fans {
		u.Fans = append(u.Fans, uiFan{Label: f.Label, Value: rpmText(f.RPM), Pump: f.Pump})
	}
	if r.Sensors == "" {
		u.SensorHint = "Start HWiNFO with sensor sharing on to see the CPU temperature and fans"
	}

	if e != nil {
		u.BootEnergy = energyText(e.BootWh)
		u.TodayEnergy = energyText(e.DayWh)
		u.MonthEnergy = energyText(e.MonthWh)
		u.PeakW = wholeWatts(e.BootPeakW)
		if e.BootSeconds > 0 {
			u.AverageW = wholeWatts(e.BootWh * 3600 / e.BootSeconds)
		}
		u.Spark, u.SparkMax = e.spark(now)
	}
	return u
}

// powerSampler reads the PC's power; each Sample covers the time since the previous one.
type powerSampler interface {
	Sample() rawPower
}

// MARK: - Store and loop

// SetPower keeps the latest desktop reading (with the user's rest-of-system estimate) and adds
// it to the energy log.
func (s *Store) SetPower(raw rawPower) {
	now := time.Now()
	s.mu.Lock()
	r := buildReading(raw, s.custom.rest(), now)
	s.power = &r
	if s.energy == nil {
		s.energy = loadEnergy(s.dataDir)
	}
	s.energy.add(r.Total(), now, bootTime(), powerInterval)
	s.energy.saveEvery(now, time.Minute)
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

// OpenFanTool starts the fan app found on this PC (Armoury Crate or Fan Xpert).
func (s *Store) OpenFanTool() {
	if t := s.fanTool; t != nil {
		_ = t.open()
	}
}

// powerLoop samples every 2 seconds on a PC without a battery; laptops keep the battery card
// and never start the counters.
func (a *App) powerLoop() {
	if readComputer().HasBattery {
		return
	}
	a.store.mu.Lock()
	a.store.fanTool = findFanTool()
	a.store.mu.Unlock()
	sampler := newPowerSampler()
	tick := time.NewTicker(powerInterval)
	defer tick.Stop()
	for range tick.C {
		a.store.SetPower(sampler.Sample())
	}
}

const powerInterval = 2 * time.Second

// dumpReadings writes a sample's readings (two samples 2 s apart, the counters are rates) to
// path, for checking a PC's numbers without its screen: `Batron.exe --dump-readings out.json`.
func dumpReadings(path, dataDir string, rest float64) error {
	sampler := newPowerSampler()
	sampler.Sample()
	mac := make(chan *macBattery, 1)
	go func() { mac <- findMacBattery(nil) }()
	time.Sleep(powerInterval)
	raw := sampler.Sample()
	now := time.Now()
	c := readComputer()
	reading := buildReading(raw, rest, now)
	energy := loadEnergy(dataDir)
	tool := findFanTool()
	toolName := ""
	if tool != nil {
		toolName = tool.Name
	}
	out := map[string]any{
		"version":       version,
		"hasBattery":    c.HasBattery,
		"raw":           raw,
		"reading":       reading,
		"energyWh":      map[string]any{"boot": energy.BootWh, "today": energy.DayWh, "month": energy.MonthWh, "bootPeakW": energy.BootPeakW, "bootSeconds": energy.BootSeconds, "file": energy.path},
		"uptime":        time.Since(bootTime()).Round(time.Second).String(),
		"bootTime":      bootTime().Format(time.RFC3339),
		"gpuTempC":      reading.GPUTempC,
		"gpuFanPercent": reading.GPUFanPct,
		"cpuTempC":      reading.CPUTempC,
		"fans":          reading.Fans,
		"hwinfoSource":  reading.Sensors,
		"fanTool":       tool,
		"macBattery":    <-mac,
		"panel":         powerUI(reading, energy, time.Since(bootTime()), toolName, now),
	}
	data, err := json.MarshalIndent(out, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(path, data, 0o644)
}
