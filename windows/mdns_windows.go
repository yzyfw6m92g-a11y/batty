//go:build windows

package main

import (
	"encoding/binary"
	"errors"
	"strconv"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	dnsapi                   = windows.NewLazySystemDLL("dnsapi.dll")
	procDnsConstructInstance = dnsapi.NewProc("DnsServiceConstructInstance")
	procDnsFreeInstance      = dnsapi.NewProc("DnsServiceFreeInstance")
	procDnsRegister          = dnsapi.NewProc("DnsServiceRegister")
	procDnsDeRegister        = dnsapi.NewProc("DnsServiceDeRegister")
)

// DNS_SERVICE_REGISTER_REQUEST
type dnsServiceRegisterRequest struct {
	Version         uint32
	InterfaceIndex  uint32
	ServiceInstance uintptr
	Callback        uintptr
	Context         uintptr
	Credentials     uintptr
	UnicastEnabled  int32
}

const dnsRequestPending = 9506

var dnsRegisterDone = windows.NewCallback(func(status uint32, context uintptr, instance uintptr) uintptr { return 0 })

// advertise announces the server through Windows' own mDNS responder (Windows 10 1809 and
// later), so it never competes with it for port 5353; a Go responder is the fallback.
func advertise(name string, port int) (stop func(), err error) {
	if stop, err := advertiseNative(name, port); err == nil {
		return stop, nil
	}
	return advertiseZeroconf(name, port)
}

func advertiseNative(name string, port int) (func(), error) {
	if procDnsRegister.Find() != nil || procDnsConstructInstance.Find() != nil {
		return nil, errors.New("DnsServiceRegister needs Windows 10 1809 or later")
	}
	host, err := windows.ComputerName()
	if err != nil || host == "" {
		host = "batron-pc"
	}
	service, _ := windows.UTF16PtrFromString(instanceName(name) + "." + serviceType + ".local")
	hostName, _ := windows.UTF16PtrFromString(host + ".local")

	var ip4 *uint32
	if ip := lanIPv4(); ip != nil {
		v := binary.LittleEndian.Uint32(ip) // IP4_ADDRESS: network byte order in memory
		ip4 = &v
	}
	instance, _, _ := procDnsConstructInstance.Call(
		uintptr(unsafe.Pointer(service)), uintptr(unsafe.Pointer(hostName)),
		uintptr(unsafe.Pointer(ip4)), 0, uintptr(port), 0, 0, 0, 0, 0)
	if instance == 0 {
		return nil, errors.New("DnsServiceConstructInstance failed")
	}
	req := &dnsServiceRegisterRequest{Version: 1, ServiceInstance: instance, Callback: dnsRegisterDone}
	r, _, _ := procDnsRegister.Call(uintptr(unsafe.Pointer(req)), 0)
	if r != dnsRequestPending && r != 0 {
		procDnsFreeInstance.Call(instance)
		return nil, errors.New("DnsServiceRegister: " + strconv.Itoa(int(r)))
	}
	keep = append(keep, req) // the request must stay alive while registered
	return func() {
		procDnsDeRegister.Call(uintptr(unsafe.Pointer(req)), 0)
		procDnsFreeInstance.Call(instance)
	}, nil
}

var keep []*dnsServiceRegisterRequest
