//go:build windows

package main

// CPU temperature and fan speeds come from HWiNFO, which already reads the motherboard's
// sensors with its own driver: Batrón installs no driver of its own (on purpose: no
// WinRing0/PawnIO). HWiNFO shares its readings two ways, both read here:
//   - shared memory "Global\HWiNFO_SENS_SM2" (Settings → "Shared Memory Support")
//   - the registry, HKCU\Software\HWiNFO64\VSB (per-sensor "Report value in Gadget")
// When neither is on, the card shows a hint instead.

import (
	"strconv"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

var procOpenFileMappingW = kernel32.NewProc("OpenFileMappingW")

func readHWiNFO() hwSensors {
	diag := map[string]any{}
	if rs, err := hwinfoSharedMemory(); err == nil && len(rs) > 0 {
		s := pickSensors(rs)
		s.source, s.diag = "shared memory", diag
		diag["readings"] = len(rs)
		return s
	} else if err != nil {
		diag["sharedMemory"] = err.Error()
	}
	if rs, err := hwinfoRegistry(); err == nil && len(rs) > 0 {
		s := pickSensors(rs)
		s.source, s.diag = "registry", diag
		diag["readings"] = len(rs)
		return s
	} else if err != nil {
		diag["registry"] = err.Error()
	}
	return hwSensors{diag: diag}
}

// hwinfoSharedMemory reads HWiNFO_SENSORS_SHARED_MEM2 (packed): a header, then the sensors
// (id, instance, 128-byte name, 128-byte user name) and the readings (type, sensor index,
// id, 128-byte label, 128-byte user label, 16-byte unit, then value/min/max/avg doubles).
func hwinfoSharedMemory() ([]hwReading, error) {
	name, _ := windows.UTF16PtrFromString(`Global\HWiNFO_SENS_SM2`)
	h, _, err := procOpenFileMappingW.Call(windows.FILE_MAP_READ, 0, uintptr(unsafe.Pointer(name)))
	if h == 0 {
		return nil, err
	}
	defer windows.CloseHandle(windows.Handle(h))
	addr, err := windows.MapViewOfFile(windows.Handle(h), windows.FILE_MAP_READ, 0, 0, 0)
	if err != nil {
		return nil, err
	}
	defer windows.UnmapViewOfFile(addr)
	var info windows.MemoryBasicInformation
	if err := windows.VirtualQuery(addr, &info, unsafe.Sizeof(info)); err != nil {
		return nil, err
	}
	mem := unsafe.Slice((*byte)(unsafe.Pointer(addr)), info.RegionSize)
	return parseHWiNFO(mem)
}

// hwinfoRegistry reads the gadget values: SensorN, LabelN, ValueN ("45 °C") and ValueRawN.
func hwinfoRegistry() ([]hwReading, error) {
	k, err := registry.OpenKey(registry.CURRENT_USER, `Software\HWiNFO64\VSB`, registry.QUERY_VALUE)
	if err != nil {
		return nil, err
	}
	defer k.Close()
	var out []hwReading
	for i := 0; i < 512; i++ {
		n := strconv.Itoa(i)
		label, _, err := k.GetStringValue("Label" + n)
		if err != nil {
			break
		}
		shown, _, _ := k.GetStringValue("Value" + n)
		raw, _, _ := k.GetStringValue("ValueRaw" + n)
		sensor, _, _ := k.GetStringValue("Sensor" + n)
		v, err := strconv.ParseFloat(strings.TrimSpace(strings.ReplaceAll(raw, ",", ".")), 64)
		if err != nil {
			continue
		}
		r := hwReading{sensor: sensor, label: label, value: v}
		switch {
		case strings.Contains(shown, "°C"):
			r.kind = hwTemp
		case strings.Contains(strings.ToUpper(shown), "RPM"):
			r.kind = hwFan
		}
		out = append(out, r)
	}
	return out, nil
}
