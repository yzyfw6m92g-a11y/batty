package main

import (
	"net"
	"strings"

	"github.com/grandcat/zeroconf"
)

const serviceType = "_batterybar._tcp"

// advertiseZeroconf announces the server over mDNS with a Go responder (the fallback on
// Windows, where the system's own responder is tried first).
func advertiseZeroconf(name string, port int) (stop func(), err error) {
	server, err := zeroconf.Register(instanceName(name), serviceType, "local.", port, []string{"app=batron"}, nil)
	if err != nil {
		return nil, err
	}
	return server.Shutdown, nil
}

// instanceName: what phones see as this computer's name (no dots, they'd split the label).
func instanceName(name string) string {
	name = strings.TrimSpace(strings.ReplaceAll(name, ".", " "))
	if name == "" {
		name = "Batrón"
	}
	return truncate(name, 60)
}

// lanIPv4 is the address phones on this network reach the PC at: the one the default route
// uses. Dialling UDP sends nothing; it only picks the interface.
func lanIPv4() net.IP {
	conn, err := net.Dial("udp4", "192.0.2.1:9")
	if err != nil {
		return nil
	}
	defer conn.Close()
	if addr, ok := conn.LocalAddr().(*net.UDPAddr); ok {
		return addr.IP.To4()
	}
	return nil
}
