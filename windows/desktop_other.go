//go:build !windows

package main

import "time"

type fanTool struct {
	Name   string `json:"name"`
	Target string `json:"target"`
}

func (t *fanTool) open() error { return nil }

func findFanTool() *fanTool { return &fanTool{Name: "Armoury Crate", Target: "preview"} }

var previewBoot = time.Now().Add(-(3*24*time.Hour + 4*time.Hour + 12*time.Minute))

func bootTime() time.Time { return previewBoot }
