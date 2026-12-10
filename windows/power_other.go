//go:build !windows

package main

// The preview's stand-in: a desktop drawing a believable amount, or (with -readings) the
// numbers a real PC wrote with --dump-readings.

import (
	"encoding/json"
	"math/rand"
	"os"
)

var previewReadings string // -readings file.json

type samplePower struct{}

func newPowerSampler() powerSampler { return samplePower{} }

func (samplePower) Sample() rawPower {
	if previewReadings != "" {
		if data, err := os.ReadFile(previewReadings); err == nil {
			var dump struct {
				Raw rawPower `json:"raw"`
			}
			if json.Unmarshal(data, &dump) == nil {
				return dump.Raw
			}
		}
	}
	j := func(v float64) float64 { return v * (0.95 + rand.Float64()*0.1) }
	f := func(v float64) *float64 { return &v }
	return rawPower{
		CPUWatts: j(102), CPUOK: true, GPUWatts: j(81), GPUOK: true,
		CPUByApp: map[string]float64{"chrome": j(3.1), "chrome#1": j(1.2), "Discord": j(0.9), "Code": j(1.6),
			"dwm": j(0.7), "explorer": j(0.2), "Spotify": j(0.4), "System": j(0.5), "Idle": 90, "_Total": 100},
		GPUTempC: f(j(46)), GPUFanPct: f(30), CPUTempC: f(j(58)),
		Fans:         []Fan{{Label: "Chassis Fan 1", RPM: j(1180)}, {Label: "AIO Pump", RPM: j(2760), Pump: true}},
		SensorSource: "shared memory",
	}
}
