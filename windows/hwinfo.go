package main

// Reading HWiNFO's shared sensors (the platform part opens them: hwinfo_windows.go).

import (
	"encoding/binary"
	"math"
	"sort"
	"strings"
)

type hwSensors struct {
	cpuTemp *float64
	fans    []Fan
	source  string // "shared memory", "registry" or ""
	diag    map[string]any
}

// One reading as HWiNFO labels it.
type hwReading struct {
	sensor string // "ASUS ROG CROSSHAIR X870E HERO (Nuvoton NCT6799D)"
	label  string // "CPU (Tctl/Tdie)", "Chassis Fan 1", "AIO Pump"
	kind   int    // 1 temperature, 3 fan
	value  float64
}

const (
	hwTemp = 1
	hwFan  = 3
)

// pickSensors finds the CPU temperature (Tctl/Tdie on AMD, the package on Intel) and the
// motherboard's fans and pump. The graphics card's own fans are left out (NVML shows those).
func pickSensors(rs []hwReading) hwSensors {
	var s hwSensors
	best := 0
	for _, r := range rs {
		if r.kind != hwTemp || r.value <= 0 || r.value > 150 {
			continue
		}
		l := strings.ToLower(r.label)
		rank := 0
		switch {
		case strings.Contains(l, "tctl/tdie"):
			rank = 5
		case strings.Contains(l, "cpu package"):
			rank = 4
		case strings.Contains(l, "cpu die (average)"):
			rank = 3
		case strings.HasPrefix(l, "cpu") && !strings.Contains(l, "gpu"):
			rank = 1
		}
		if rank > best {
			v := r.value
			s.cpuTemp, best = &v, rank
		}
	}
	seen := map[string]bool{}
	for _, r := range rs {
		if r.kind != hwFan {
			continue
		}
		l := strings.ToLower(r.label)
		ls := strings.ToLower(r.sensor)
		if strings.Contains(l, "gpu") || strings.Contains(ls, "gpu") || seen[l] {
			continue
		}
		pump := strings.Contains(l, "pump") || strings.Contains(l, "aio")
		if r.value < 1 && !pump {
			continue // a header with nothing plugged in
		}
		seen[l] = true
		s.fans = append(s.fans, Fan{Label: r.label, RPM: r.value, Pump: pump})
	}
	sort.SliceStable(s.fans, func(i, j int) bool { return !s.fans[i].Pump && s.fans[j].Pump })
	if len(s.fans) > 4 {
		s.fans = s.fans[:4]
	}
	return s
}

type hwError string

func (e hwError) Error() string { return string(e) }

func parseHWiNFO(mem []byte) ([]hwReading, error) {
	if len(mem) < 44 {
		return nil, hwError("too small")
	}
	u32 := func(off int) int { return int(binary.LittleEndian.Uint32(mem[off:])) }
	switch string(mem[0:4]) {
	case "HWiS":
	case "DEAD":
		return nil, hwError("HWiNFO stopped sharing")
	default:
		return nil, hwError("not HWiNFO's layout")
	}
	sOff, sSize, sNum := u32(20), u32(24), u32(28)
	rOff, rSize, rNum := u32(32), u32(36), u32(40)
	if sSize < 264 || rSize < 292 || sOff+sSize*sNum > len(mem) || rOff+rSize*rNum > len(mem) {
		return nil, hwError("sizes out of range")
	}
	text := func(b []byte) string {
		if i := strings.IndexByte(string(b), 0); i >= 0 {
			b = b[:i]
		}
		return latin1(b)
	}
	sensors := make([]string, sNum)
	for i := range sensors {
		e := mem[sOff+i*sSize:]
		sensors[i] = text(e[136:264])
		if sensors[i] == "" {
			sensors[i] = text(e[8:136])
		}
	}
	var out []hwReading
	for i := 0; i < rNum; i++ {
		e := mem[rOff+i*rSize:]
		r := hwReading{kind: int(binary.LittleEndian.Uint32(e[0:])), label: text(e[140:268])}
		if r.label == "" {
			r.label = text(e[12:140])
		}
		if idx := int(binary.LittleEndian.Uint32(e[4:])); idx < len(sensors) {
			r.sensor = sensors[idx]
		}
		r.value = math.Float64frombits(binary.LittleEndian.Uint64(e[284:]))
		out = append(out, r)
	}
	return out, nil
}

// latin1: HWiNFO's names are in the system code page; the ones that matter are ASCII plus "°".
func latin1(b []byte) string {
	r := make([]rune, len(b))
	for i, c := range b {
		r[i] = rune(c)
	}
	return string(r)
}
