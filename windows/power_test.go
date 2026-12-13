package main

import (
	"encoding/binary"
	"math"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestBuildReading(t *testing.T) {
	r := buildReading(rawPower{CPUWatts: 100, CPUOK: true, GPUWatts: 80, GPUOK: true, CPUBusy: 124}, 50, time.Now())
	if r.Total() != 230 || r.CPUPercent != 100 || r.Fans == nil {
		t.Fatalf("%+v", r)
	}
	if r := buildReading(rawPower{CPUWatts: 100, GPUWatts: 80}, 0, time.Now()); r.Total() != 0 {
		t.Fatalf("unread watts counted: %v", r.Total())
	}
}

func TestPowerUI(t *testing.T) {
	temp := 61.6
	r := buildReading(rawPower{CPUWatts: 60, CPUOK: true, CPUBusy: 10, CPUTempC: &temp,
		Fans: []Fan{{Label: "AIO Pump", RPM: 2760, Pump: true}}, SensorSource: "registry"}, 0, time.Now())
	u := powerUI(r, nil, 26*time.Hour+5*time.Minute, "", time.Now())
	if u.GPU != nil || u.Rest != nil || *u.CPU != "60 W" || u.Total != "60" || *u.CPUTemp != "62°C" {
		t.Fatalf("%+v", u)
	}
	if u.CPUUse != 10 || u.Fans[0].Value != "2,760 RPM" || u.Uptime != "1d 2h" || u.SensorHint != "" {
		t.Fatalf("%+v %q", u.Fans, u.Uptime)
	}
	if powerUI(buildReading(rawPower{}, 0, time.Now()), nil, 0, "", time.Now()).SensorHint == "" {
		t.Fatal("no hint without HWiNFO")
	}
}

func TestEnergyLog(t *testing.T) {
	e := loadEnergy(t.TempDir())
	boot := time.Date(2026, 12, 10, 8, 0, 0, 0, time.Local)
	now := boot.Add(time.Hour)
	// 1 hour at 200 W, sampled every 2 s.
	for i := 0; i < 1800; i++ {
		now = now.Add(2 * time.Second)
		e.add(200, now, boot, 2*time.Second)
	}
	if math.Abs(e.BootWh-200) > 0.5 || math.Abs(e.DayWh-200) > 0.5 || e.BootPeakW != 200 {
		t.Fatalf("wh %v day %v", e.BootWh, e.DayWh)
	}
	// Asleep for 8 hours: counted as one sample, not 8 hours.
	now = now.Add(8 * time.Hour)
	e.add(200, now, boot, 2*time.Second)
	if e.BootWh > 201 {
		t.Fatalf("sleep billed: %v", e.BootWh)
	}
	// A restart (new boot) clears this boot's total but not the day's.
	e.add(100, now.Add(2*time.Second), now, 2*time.Second)
	if e.BootWh > 0.1 || e.DayWh < 200 {
		t.Fatalf("after reboot boot %v day %v", e.BootWh, e.DayWh)
	}
	spark, max := e.spark(now)
	if len(spark) != slotCount || max < 199 || max > 201 {
		t.Fatalf("spark max %v", max)
	}
	// Saved and read back.
	e.save()
	if back := loadEnergy(filepath.Dir(e.path)); back.DayWh != e.DayWh {
		t.Fatalf("saved %v read %v", e.DayWh, back.DayWh)
	}
}

func TestParseHWiNFO(t *testing.T) {
	const sSize, rSize = 264, 316
	sOff, rOff := 44, 44+sSize
	mem := make([]byte, rOff+3*rSize)
	copy(mem, "HWiS")
	put := func(off, v int) { binary.LittleEndian.PutUint32(mem[off:], uint32(v)) }
	put(20, sOff)
	put(24, sSize)
	put(28, 1)
	put(32, rOff)
	put(36, rSize)
	put(40, 3)
	copy(mem[sOff+8:], "ASUS ROG (Nuvoton)")
	reading := func(i, kind int, label string, v float64) {
		e := mem[rOff+i*rSize:]
		binary.LittleEndian.PutUint32(e[0:], uint32(kind))
		copy(e[12:], label)
		binary.LittleEndian.PutUint64(e[284:], math.Float64bits(v))
	}
	reading(0, hwTemp, "CPU (Tctl/Tdie)", 63.4)
	reading(1, hwFan, "Chassis Fan 1", 1180)
	reading(2, hwFan, "AIO Pump", 2760)
	rs, err := parseHWiNFO(mem)
	if err != nil || len(rs) != 3 || rs[0].sensor != "ASUS ROG (Nuvoton)" {
		t.Fatalf("%v %+v", err, rs)
	}
	s := pickSensors(append(rs, hwReading{label: "GPU Fan1", kind: hwFan, value: 900}, hwReading{label: "CPU_OPT", kind: hwFan}))
	if s.cpuTemp == nil || *s.cpuTemp != 63.4 || len(s.fans) != 2 || s.fans[0].Label != "Chassis Fan 1" || !s.fans[1].Pump {
		t.Fatalf("%+v %+v", s, s.fans)
	}
	copy(mem, "DEAD")
	if _, err := parseHWiNFO(mem); err == nil {
		t.Fatal("DEAD accepted")
	}
}

func TestNextRest(t *testing.T) {
	if nextRest(50) != 75 || nextRest(0) != 30 || nextRest(12) != 30 {
		t.Fatal("cycle")
	}
}

func TestMacUI(t *testing.T) {
	now := time.Now()
	if macUI(&macBattery{Name: "M", Percent: 50, At: now.Add(-3 * time.Hour)}, now) != nil {
		t.Fatal("old Mac shown")
	}
	if m := macUI(&macBattery{Name: "M", Percent: 15, At: now.Add(-20 * time.Minute)}, now); m == nil || !m.Stale || !m.Low {
		t.Fatalf("%+v", m)
	}
}

func TestDesktopStatusUnchanged(t *testing.T) {
	// A desktop still sends no "pc" battery to the phones and the Mac.
	s := NewStore(t.TempDir())
	s.computer = Computer{Name: "Desk"}
	s.SetPower(rawPower{CPUWatts: 50, CPUOK: true})
	if st := s.UIState(); st.Power == nil || st.Power.BootEnergy == "" {
		t.Fatal("no power card")
	}
	if b := string(s.StatusJSON()); strings.Contains(b, `"kind":"pc"`) {
		t.Fatalf("desktop sent a battery: %s", b)
	}
}

func TestPinRemembered(t *testing.T) {
	dir := t.TempDir()
	s := NewStore(dir)
	s.TogglePin()
	if !s.Pinned() || !s.UIState().Pinned {
		t.Fatal("not pinned")
	}
	if !NewStore(dir).Pinned() {
		t.Fatal("pin not remembered")
	}
}

func TestMacPeersFrom(t *testing.T) {
	status := []byte(`{"Peer":{"a":{"OS":"macOS","Online":true,"TailscaleIPs":["100.91.1.2","fd7a::1"]},
		"b":{"OS":"windows","Online":true,"TailscaleIPs":["100.91.1.3"]},
		"c":{"OS":"macOS","Online":false,"TailscaleIPs":["100.91.1.4"]}}}`)
	got := macPeersFrom(status)
	if len(got) != 1 || got[0] != "100.91.1.2" {
		t.Fatalf("want only the online Mac's IPv4, got %v", got)
	}
}
