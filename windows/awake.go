package main

import (
	"runtime"
	"sync"
	"time"
)

// AwakeState is Stay Awake as the panel shows it.
type AwakeState struct {
	On     bool    `json:"on"`
	Mode   string  `json:"mode"`   // "15m", "1h", "6h" or "battery"
	EndsAt float64 `json:"endsAt"` // ms since 1970; 0 for "battery"
}

var awakeDurations = map[string]time.Duration{"15m": 15 * time.Minute, "1h": time.Hour, "6h": 6 * time.Hour}

// Awake keeps the PC from going to sleep for a while, or until the battery is nearly empty.
// Windows ties that request to the thread that makes it, so one locked thread owns it.
type Awake struct {
	mu       sync.Mutex
	state    AwakeState
	timer    *time.Timer
	onChange func()
	requests chan bool
}

func NewAwake(onChange func()) *Awake {
	a := &Awake{onChange: onChange, requests: make(chan bool, 8)}
	go func() {
		runtime.LockOSThread()
		for on := range a.requests {
			setAwake(on)
		}
	}()
	return a
}

func (a *Awake) State() AwakeState {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.state
}

// Select turns a mode on, or off again when it's the one already on (like the Mac panel).
func (a *Awake) Select(mode string) {
	a.mu.Lock()
	if a.timer != nil {
		a.timer.Stop()
		a.timer = nil
	}
	if a.state.On && a.state.Mode == mode {
		a.state = AwakeState{}
	} else if d, ok := awakeDurations[mode]; ok {
		a.state = AwakeState{On: true, Mode: mode, EndsAt: msec(time.Now().Add(d))}
		a.timer = time.AfterFunc(d, a.Off)
	} else if mode == "battery" {
		a.state = AwakeState{On: true, Mode: mode}
	} else {
		a.state = AwakeState{}
	}
	on := a.state.On
	a.mu.Unlock()
	a.requests <- on
	a.onChange()
}

func (a *Awake) Off() {
	a.mu.Lock()
	if a.timer != nil {
		a.timer.Stop()
		a.timer = nil
	}
	was := a.state.On
	a.state = AwakeState{}
	a.mu.Unlock()
	if was {
		a.requests <- false
		a.onChange()
	}
}

// CheckBattery ends "Battery" mode at 3%, so staying awake never drains the PC flat.
func (a *Awake) CheckBattery(c Computer) {
	a.mu.Lock()
	stop := a.state.On && a.state.Mode == "battery" && c.HasBattery && !c.PluggedIn && c.Percent <= 3
	a.mu.Unlock()
	if stop {
		a.Off()
	}
}
