//go:build windows

package main

// Desktop power readings, all without admin rights:
//   - CPU package watts: the "Energy Meter" performance counters (RAPL, in milliwatts); the
//     instance ending "_pkg" is the processor package ("_total" reads 0).
//   - GPU watts: NVIDIA's NVML (nvml.dll, milliwatts), else nvidia-smi; none on other cards.
//   - How busy the processor is: "\Processor Information(_Total)\% Processor Utility" (one
//     instance; per-process counters were dropped in 2.2.0).
//   - GPU temperature and fan: NVML too.
//   - CPU temperature and fans: HWiNFO's sensor sharing (see hwinfo_windows.go); no driver.
// The counters are rates, so one query stays open and each Sample covers the time since the
// last one.

import (
	"context"
	"os/exec"
	"strconv"
	"strings"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	pdh                          = windows.NewLazySystemDLL("pdh.dll")
	procPdhOpenQueryW            = pdh.NewProc("PdhOpenQueryW")
	procPdhAddEnglishCounterW    = pdh.NewProc("PdhAddEnglishCounterW")
	procPdhCollectQueryData      = pdh.NewProc("PdhCollectQueryData")
	procPdhGetFormattedCounterAr = pdh.NewProc("PdhGetFormattedCounterArrayW")
	procPdhCloseQuery            = pdh.NewProc("PdhCloseQuery")

	procGetActiveProcessorCount = kernel32.NewProc("GetActiveProcessorCount")
)

const (
	pdhFmtDouble   = 0x00000200
	pdhFmtNoCap100 = 0x00008000
	pdhMoreData    = 0x800007D2
)

// PDH_FMT_COUNTERVALUE_ITEM_W: a name pointer, then {CStatus DWORD; union {…double…}}.
type pdhItem struct {
	name   *uint16
	status uint32
	_      uint32
	value  float64
}

type pdhQuery struct {
	handle   uintptr
	energy   uintptr // 0 when the counter set isn't there
	busy     uintptr
	addErrs  map[string]string
	samples  int
	logicals int
}

func openPDH() *pdhQuery {
	q := &pdhQuery{addErrs: map[string]string{}, logicals: logicalProcessors()}
	if err := procPdhOpenQueryW.Find(); err != nil {
		q.addErrs["pdh"] = err.Error()
		return q
	}
	if r, _, _ := procPdhOpenQueryW.Call(0, 0, uintptr(unsafe.Pointer(&q.handle))); r != 0 {
		q.addErrs["open"] = "0x" + strconv.FormatUint(uint64(r), 16)
		q.handle = 0
		return q
	}
	add := func(path string) uintptr {
		var c uintptr
		p, _ := windows.UTF16PtrFromString(path)
		if r, _, _ := procPdhAddEnglishCounterW.Call(q.handle, uintptr(unsafe.Pointer(p)), 0, uintptr(unsafe.Pointer(&c))); r != 0 {
			q.addErrs[path] = "0x" + strconv.FormatUint(uint64(r), 16)
			return 0
		}
		return c
	}
	q.energy = add(`\Energy Meter(*)\Power`)
	q.busy = add(`\Processor Information(_Total)\% Processor Utility`)
	if q.busy == 0 {
		q.busy = add(`\Processor(_Total)\% Processor Time`)
	}
	procPdhCollectQueryData.Call(q.handle) // rates need a first collection to compare against
	return q
}

func (q *pdhQuery) collect() bool {
	if q.handle == 0 {
		return false
	}
	r, _, _ := procPdhCollectQueryData.Call(q.handle)
	q.samples++
	return r == 0
}

// values reads every instance of a counter: name → value.
func (q *pdhQuery) values(counter uintptr) map[string]float64 {
	out := map[string]float64{}
	if counter == 0 {
		return out
	}
	var size, count uint32
	r, _, _ := procPdhGetFormattedCounterAr.Call(counter, pdhFmtDouble|pdhFmtNoCap100,
		uintptr(unsafe.Pointer(&size)), uintptr(unsafe.Pointer(&count)), 0)
	if uint32(r) != pdhMoreData || size == 0 {
		return out
	}
	itemSize := uint32(unsafe.Sizeof(pdhItem{}))
	buf := make([]pdhItem, size/itemSize+1) // the names live in the same buffer, after the items
	r, _, _ = procPdhGetFormattedCounterAr.Call(counter, pdhFmtDouble|pdhFmtNoCap100,
		uintptr(unsafe.Pointer(&size)), uintptr(unsafe.Pointer(&count)), uintptr(unsafe.Pointer(&buf[0])))
	if r != 0 {
		return out
	}
	for _, it := range buf[:count] {
		if it.status != 0 && it.status != 1 { // PDH_CSTATUS_VALID_DATA, PDH_CSTATUS_NEW_DATA
			continue
		}
		name := windows.UTF16PtrToString(it.name)
		out[name] += it.value
	}
	return out
}

func logicalProcessors() int {
	if procGetActiveProcessorCount.Find() == nil {
		if r, _, _ := procGetActiveProcessorCount.Call(0xFFFF); r > 0 { // ALL_PROCESSOR_GROUPS
			return int(r)
		}
	}
	return 1
}

// MARK: - NVIDIA

var (
	nvml                  = windows.NewLazySystemDLL("nvml.dll")
	procNvmlInit          = nvml.NewProc("nvmlInit_v2")
	procNvmlCount         = nvml.NewProc("nvmlDeviceGetCount_v2")
	procNvmlHandleByIndex = nvml.NewProc("nvmlDeviceGetHandleByIndex_v2")
	procNvmlGetPowerUsage = nvml.NewProc("nvmlDeviceGetPowerUsage")
	procNvmlGetName       = nvml.NewProc("nvmlDeviceGetName")
	nvidiaSMIPath         = `C:\Windows\System32\nvidia-smi.exe`
)

type gpuMeter struct {
	handles []uintptr
	names   []string
	source  string // "nvml", "nvidia-smi" or ""
	err     string
}

func openGPU() *gpuMeter {
	g := &gpuMeter{}
	if err := procNvmlInit.Find(); err == nil {
		if r, _, _ := procNvmlInit.Call(); r == 0 {
			var n uint32
			procNvmlCount.Call(uintptr(unsafe.Pointer(&n)))
			for i := uint32(0); i < n; i++ {
				var h uintptr
				if r, _, _ := procNvmlHandleByIndex.Call(uintptr(i), uintptr(unsafe.Pointer(&h))); r == 0 {
					g.handles = append(g.handles, h)
					name := make([]byte, 96)
					procNvmlGetName.Call(h, uintptr(unsafe.Pointer(&name[0])), uintptr(len(name)))
					g.names = append(g.names, strings.TrimRight(string(name), "\x00"))
				}
			}
			if len(g.handles) > 0 {
				g.source = "nvml"
				return g
			}
			g.err = "nvml: no devices"
		} else {
			g.err = "nvmlInit_v2: " + strconv.Itoa(int(r))
		}
	} else {
		g.err = "nvml.dll: " + err.Error()
	}
	if p, err := exec.LookPath("nvidia-smi.exe"); err == nil {
		nvidiaSMIPath = p
		g.source = "nvidia-smi"
	} else if _, err := exec.LookPath(nvidiaSMIPath); err == nil {
		g.source = "nvidia-smi"
	}
	return g
}

func (g *gpuMeter) watts() (float64, bool) {
	switch g.source {
	case "nvml":
		total, ok := 0.0, false
		for _, h := range g.handles {
			var mw uint32
			if r, _, _ := procNvmlGetPowerUsage.Call(h, uintptr(unsafe.Pointer(&mw))); r == 0 {
				total += float64(mw) / 1000
				ok = true
			}
		}
		return total, ok
	case "nvidia-smi":
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		out, err := hiddenCommand(ctx, nvidiaSMIPath, "--query-gpu=power.draw", "--format=csv,noheader,nounits").Output()
		if err != nil {
			return 0, false
		}
		total, ok := 0.0, false
		for _, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
			if v, err := strconv.ParseFloat(strings.TrimSpace(line), 64); err == nil {
				total += v
				ok = true
			}
		}
		return total, ok
	}
	return 0, false
}

// temps reads the hottest card's temperature and its fan speed (percent), NVML only.
func (g *gpuMeter) temps() (temp, fan *float64) {
	if g.source != "nvml" {
		return nil, nil
	}
	for _, h := range g.handles {
		var t, f uint32
		if r, _, _ := procNvmlGetTemperature.Call(h, 0 /* NVML_TEMPERATURE_GPU */, uintptr(unsafe.Pointer(&t))); r == 0 {
			if v := float64(t); temp == nil || v > *temp {
				temp = &v
			}
		}
		if procNvmlGetFanSpeed.Find() == nil {
			if r, _, _ := procNvmlGetFanSpeed.Call(h, uintptr(unsafe.Pointer(&f))); r == 0 {
				if v := float64(f); fan == nil || v > *fan {
					fan = &v
				}
			}
		}
	}
	return temp, fan
}

// MARK: - Sampler

type windowsPowerSampler struct {
	q *pdhQuery
	g *gpuMeter
}

func newPowerSampler() powerSampler {
	return &windowsPowerSampler{q: openPDH(), g: openGPU()}
}

func (s *windowsPowerSampler) Sample() rawPower {
	raw := rawPower{}
	s.q.collect()

	energy := s.q.values(s.q.energy)
	for name, mw := range energy {
		if strings.HasSuffix(strings.ToLower(name), "_pkg") {
			raw.CPUWatts += mw / 1000
			raw.CPUOK = true
		}
	}

	for _, pct := range s.q.values(s.q.busy) {
		raw.CPUBusy = clamp(pct, 0, 100)
	}

	raw.GPUWatts, raw.GPUOK = s.g.watts()
	raw.GPUTempC, raw.GPUFanPct = s.g.temps()

	sensors := readHWiNFO()
	raw.CPUTempC, raw.Fans, raw.SensorSource = sensors.cpuTemp, sensors.fans, sensors.source

	energyNames := make([]string, 0, len(energy))
	for n, v := range energy {
		energyNames = append(energyNames, n+"="+strconv.FormatFloat(v, 'f', 0, 64)+"mW")
	}
	raw.Diag = map[string]any{
		"logicalProcessors": s.q.logicals,
		"energyInstances":   energyNames,
		"gpuSource":         s.g.source,
		"gpuError":          s.g.err,
		"gpuNames":          s.g.names,
		"counterErrors":     s.q.addErrs,
		"hwinfo":            sensors.diag,
	}
	return raw
}

var (
	procNvmlGetTemperature = nvml.NewProc("nvmlDeviceGetTemperature")
	procNvmlGetFanSpeed    = nvml.NewProc("nvmlDeviceGetFanSpeed")
)
