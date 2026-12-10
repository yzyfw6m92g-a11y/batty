package main

// The energy log: the desktop's estimated total watts added up over time, since the PC started,
// today and this month, with the last 24 hours in 10-minute averages for the sparkline. Kept in
// energy.json in Batrón's data folder so the totals survive the app restarting.

import (
	"encoding/json"
	"os"
	"path/filepath"
	"time"
)

const (
	slotLength = 10 * time.Minute
	slotCount  = 144 // 24 hours
)

type energySlot struct {
	Start   int64   `json:"t"` // unix seconds, a multiple of 600
	Wh      float64 `json:"wh"`
	Seconds float64 `json:"s"`
}

type energyLog struct {
	BootAt      int64        `json:"bootAt"` // unix seconds
	BootWh      float64      `json:"bootWh"`
	BootPeakW   float64      `json:"bootPeakW"`
	BootSeconds float64      `json:"bootSeconds"`
	Day         string       `json:"day"` // "2026-12-10", local time
	DayWh       float64      `json:"dayWh"`
	Month       string       `json:"month"` // "2026-12"
	MonthWh     float64      `json:"monthWh"`
	Slots       []energySlot `json:"slots"`

	path    string
	last    time.Time // the previous sample (not saved: a restart starts counting afresh)
	savedAt time.Time
}

func loadEnergy(dataDir string) *energyLog {
	e := &energyLog{path: filepath.Join(dataDir, "energy.json")}
	if data, err := os.ReadFile(e.path); err == nil {
		_ = json.Unmarshal(data, e)
	}
	return e
}

// add counts watts for the time since the previous sample. A gap longer than a few samples
// (sleep, the app closed) counts as one sample, so sleeping is never billed at full power.
func (e *energyLog) add(watts float64, now, boot time.Time, interval time.Duration) {
	dt := interval
	if !e.last.IsZero() {
		if d := now.Sub(e.last); d > 0 && d < 3*interval {
			dt = d
		}
	}
	e.last = now

	if b := boot.Unix(); e.BootAt == 0 || b-e.BootAt > 120 || e.BootAt-b > 120 {
		e.BootAt, e.BootWh, e.BootPeakW, e.BootSeconds = b, 0, 0, 0
	}
	day, month := now.Format("2006-01-02"), now.Format("2006-01")
	if e.Day != day {
		e.Day, e.DayWh = day, 0
	}
	if e.Month != month {
		e.Month, e.MonthWh = month, 0
	}

	wh := watts * dt.Hours()
	e.BootWh += wh
	e.BootSeconds += dt.Seconds()
	e.DayWh += wh
	e.MonthWh += wh
	if watts > e.BootPeakW {
		e.BootPeakW = watts
	}

	start := now.Truncate(slotLength).Unix()
	if n := len(e.Slots); n == 0 || e.Slots[n-1].Start != start {
		e.Slots = append(e.Slots, energySlot{Start: start})
	}
	s := &e.Slots[len(e.Slots)-1]
	s.Wh += wh
	s.Seconds += dt.Seconds()
	cutoff := now.Add(-24 * time.Hour).Unix()
	for len(e.Slots) > 0 && e.Slots[0].Start < cutoff {
		e.Slots = e.Slots[1:]
	}
}

// spark is the last 24 hours as 144 ten-minute averages (nil where the PC was off or asleep),
// oldest first, and the highest of them.
func (e *energyLog) spark(now time.Time) ([]*float64, float64) {
	out := make([]*float64, slotCount)
	first := now.Truncate(slotLength).Add(-(slotCount - 1) * slotLength).Unix()
	max := 0.0
	for _, s := range e.Slots {
		i := int((s.Start - first) / int64(slotLength/time.Second))
		if i < 0 || i >= slotCount || s.Seconds < 1 {
			continue
		}
		w := s.Wh * 3600 / s.Seconds
		out[i] = &w
		if w > max {
			max = w
		}
	}
	return out, max
}

func (e *energyLog) save() {
	data, _ := json.Marshal(e)
	writeFileAtomic(e.path, data)
}

func (e *energyLog) saveEvery(now time.Time, every time.Duration) {
	if now.Sub(e.savedAt) >= every {
		e.savedAt = now
		e.save()
	}
}
