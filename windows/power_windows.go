//go:build windows

package main

// Desktop power readings, all without admin rights:
//   - CPU package watts: the "Energy Meter" performance counters (RAPL, in milliwatts); the
//     instance ending "_pkg" is the processor package ("_total" reads 0).
//   - GPU watts: NVIDIA's NVML (nvml.dll, milliwatts), else nvidia-smi; none on other cards.
//   - Each app's processor time: "\Process(*)\% Processor Time" ÷ logical processors.
//   - Each app's GPU use: "\GPU Engine(*engtype_3D)\Utilization Percentage", whose instances
//     carry "pid_<PID>_…"; the pid is mapped to its program name.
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
	process  uintptr
	gpu      uintptr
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
	q.process = add(`\Process(*)\% Processor Time`)
	q.gpu = add(`\GPU Engine(*engtype_3D)\Utilization Percentage`)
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

// MARK: - Sampler

type windowsPowerSampler struct {
	q *pdhQuery
	g *gpuMeter
}

func newPowerSampler() powerSampler {
	return &windowsPowerSampler{q: openPDH(), g: openGPU()}
}

func (s *windowsPowerSampler) Sample() rawPower {
	raw := rawPower{CPUByApp: map[string]float64{}, GPUByApp: map[string]float64{}}
	s.q.collect()

	energy := s.q.values(s.q.energy)
	for name, mw := range energy {
		if strings.HasSuffix(strings.ToLower(name), "_pkg") {
			raw.CPUWatts += mw / 1000
			raw.CPUOK = true
		}
	}

	logicals := float64(s.q.logicals)
	for name, pct := range s.q.values(s.q.process) {
		raw.CPUByApp[name] += pct / logicals
	}

	gpu := s.q.values(s.q.gpu)
	if len(gpu) > 0 {
		names := processNames()
		for inst, pct := range gpu {
			pid := pidOf(inst)
			if pid == 0 || pct <= 0 {
				continue
			}
			name := names[pid]
			if name == "" {
				name = "pid " + strconv.Itoa(int(pid))
			}
			raw.GPUByApp[name] += pct
		}
	}

	raw.GPUWatts, raw.GPUOK = s.g.watts()

	energyNames := make([]string, 0, len(energy))
	for n, v := range energy {
		energyNames = append(energyNames, n+"="+strconv.FormatFloat(v, 'f', 0, 64)+"mW")
	}
	raw.Diag = map[string]any{
		"logicalProcessors": s.q.logicals,
		"energyInstances":   energyNames,
		"processInstances":  len(raw.CPUByApp),
		"gpuEngineCount":    len(gpu),
		"gpuSource":         s.g.source,
		"gpuError":          s.g.err,
		"gpuNames":          s.g.names,
		"counterErrors":     s.q.addErrs,
	}
	return raw
}

// pidOf reads the pid out of a GPU engine instance: "pid_1234_luid_0x…_engtype_3D".
func pidOf(instance string) uint32 {
	i := strings.Index(instance, "pid_")
	if i < 0 {
		return 0
	}
	rest := instance[i+4:]
	if j := strings.IndexByte(rest, '_'); j >= 0 {
		rest = rest[:j]
	}
	n, err := strconv.ParseUint(rest, 10, 32)
	if err != nil {
		return 0
	}
	return uint32(n)
}

// processNames maps each running pid to its program name ("chrome.exe").
func processNames() map[uint32]string {
	out := map[uint32]string{}
	snap, err := windows.CreateToolhelp32Snapshot(windows.TH32CS_SNAPPROCESS, 0)
	if err != nil {
		return out
	}
	defer windows.CloseHandle(snap)
	var e windows.ProcessEntry32
	e.Size = uint32(unsafe.Sizeof(e))
	for err = windows.Process32First(snap, &e); err == nil; err = windows.Process32Next(snap, &e) {
		out[e.ProcessID] = windows.UTF16ToString(e.ExeFile[:])
	}
	return out
}
