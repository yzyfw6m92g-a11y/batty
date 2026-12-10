package main

import (
	"testing"
	"time"
)

func TestAppName(t *testing.T) {
	for in, want := range map[string]string{"chrome#3": "chrome", "Code.exe": "Code", "_Total": "", "Idle": "", " dwm ": "dwm"} {
		if got := appName(in); got != want {
			t.Errorf("appName(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestBuildReading(t *testing.T) {
	raw := rawPower{CPUWatts: 100, CPUOK: true, GPUWatts: 80, GPUOK: true,
		CPUByApp: map[string]float64{"chrome": 3, "chrome#1": 1, "Game": 20, "Idle": 70, "_Total": 100},
		GPUByApp: map[string]float64{"chrome.exe": 5, "Game.exe": 50}}
	r := buildReading(raw, 50, time.Now())
	if r.Total() != 230 {
		t.Fatalf("total %v", r.Total())
	}
	if len(r.Apps) != 2 || r.Apps[0].Name != "Game" {
		t.Fatalf("apps %+v", r.Apps)
	}
	// Game: 20% of the CPU (20 W) + 50% of the GPU (40 W).
	if w := r.Apps[0].Watts; w < 59.9 || w > 60.1 {
		t.Errorf("game watts %v", w)
	}
	// chrome's processes add up: 4% CPU (4 W) + 5% GPU (4 W).
	if a := r.Apps[1]; a.CPU != 4 || a.Watts < 7.9 || a.Watts > 8.1 {
		t.Errorf("chrome %+v", a)
	}
	if r.CPUPercent != 24 || r.GPUPercent != 55 {
		t.Errorf("busy %v %v", r.CPUPercent, r.GPUPercent)
	}
}

func TestPowerUIWithoutGPU(t *testing.T) {
	r := buildReading(rawPower{CPUWatts: 60, CPUOK: true, CPUByApp: map[string]float64{"a": 10}}, 0, time.Now())
	u := powerUI(r)
	if u.GPU != nil || u.Rest != nil || u.CPU == nil || *u.CPU != "60 W" || u.Total != "60" {
		t.Fatalf("%+v", u)
	}
	if len(u.TopPower) != 1 || u.TopPower[0].Value != "≈ 6.0 W" || u.TopCPU[0].Value != "10%" {
		t.Fatalf("%+v %+v", u.TopPower, u.TopCPU)
	}
}

func TestNextRest(t *testing.T) {
	if nextRest(50) != 75 || nextRest(0) != 30 || nextRest(12) != 30 {
		t.Fatal("cycle")
	}
}

func TestDesktopStatusUnchanged(t *testing.T) {
	// A desktop still sends no "pc" battery to the phones and the Mac.
	s := NewStore(t.TempDir())
	s.computer = Computer{Name: "Desk"}
	s.SetPower(rawPower{CPUWatts: 50, CPUOK: true})
	if st := s.UIState(); st.Power == nil {
		t.Fatal("no power card")
	}
	if b := string(s.StatusJSON()); contains(b, `"kind":"pc"`) {
		t.Fatalf("desktop sent a battery: %s", b)
	}
}

func contains(s, sub string) bool {
	for i := 0; i+len(sub) <= len(s); i++ {
		if s[i:i+len(sub)] == sub {
			return true
		}
	}
	return false
}
