//go:build !windows

package main

func advertise(name string, port int) (stop func(), err error) { return advertiseZeroconf(name, port) }
