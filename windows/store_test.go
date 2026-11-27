package main

import (
	"encoding/json"
	"net"
	"reflect"
	"testing"
	"time"
)

func newTestStore(t *testing.T) *Store {
	t.Helper()
	return NewStore(t.TempDir())
}

func report(id, name, kind string, battery int, charging bool, watts float64, acc ...string) []byte {
	r := map[string]any{"deviceId": id, "deviceName": name, "kind": kind, "battery": battery, "charging": charging}
	if watts > 0 {
		r["watts"] = watts
	}
	var list []map[string]any
	for _, a := range acc {
		list = append(list, map[string]any{"name": a, "battery": 50})
	}
	r["accessories"] = list
	b, _ := json.Marshal(r)
	return b
}

func TestReportAndStatus(t *testing.T) {
	s := newTestStore(t)
	reply := s.HandleReport(report("p1", "Pixel 10 Pro Fold", "phone", 46, true, 18.44, "Pixel Buds Pro 2"), false)
	var st wireStatus
	if err := json.Unmarshal(reply, &st); err != nil {
		t.Fatal(err)
	}
	if st.MacName == "" || len(st.Phones) != 1 || len(st.Phones[0].Devices) != 2 {
		t.Fatalf("status: %+v", st)
	}
	if w := st.Phones[0].Devices[0].Watts; w == nil || *w != 18.4 {
		t.Fatalf("watts: %v", w)
	}
	if st.Phones[0].Devices[1].Kind != "earbuds" || st.Phones[0].Devices[1].Watts != nil {
		t.Fatalf("accessory: %+v", st.Phones[0].Devices[1])
	}
	// Not charging: watts are dropped even if sent.
	s.HandleReport(report("p1", "Pixel 10 Pro Fold", "phone", 46, false, 18, "Pixel Buds Pro 2"), false)
	if s.phones[0].Devices[0].Watts != 0 {
		t.Fatal("watts kept while not charging")
	}
}

func TestNonsenseReportsIgnored(t *testing.T) {
	s := newTestStore(t)
	for _, body := range [][]byte{
		[]byte(`{}`), []byte(`not json`),
		report("", "Name", "phone", 50, false, 0),
		report("id", "   ", "phone", 50, false, 0),
		report("id", "Name", "phone", 101, false, 0),
		report("id", "Name", "phone", -1, false, 0),
	} {
		s.HandleReport(body, false)
	}
	if len(s.phones) != 0 {
		t.Fatalf("accepted nonsense: %+v", s.phones)
	}
	s.HandleReport(report("id", "Name", "phone", 50, true, 9999), false)
	if s.phones[0].Devices[0].Watts != 0 {
		t.Fatal("absurd watts accepted")
	}
}

func TestKeepsEightPhones(t *testing.T) {
	s := newTestStore(t)
	base := time.Now()
	for i := 0; i < 10; i++ {
		var r phoneReport
		_ = json.Unmarshal(report(string(rune('a'+i)), "Phone "+string(rune('A'+i)), "phone", 50, false, 0), &r)
		s.apply(r, base.Add(time.Duration(i)*time.Minute))
	}
	if len(s.phones) != 8 {
		t.Fatalf("kept %d", len(s.phones))
	}
	for _, p := range s.phones {
		if p.DeviceID == "a" || p.DeviceID == "b" {
			t.Fatal("kept the oldest instead of the newest")
		}
	}
}

func TestPhonesPersist(t *testing.T) {
	dir := t.TempDir()
	s := NewStore(dir)
	s.HandleReport(report("p1", "Tab S9 Ultra", "tablet", 62, false, 0), false)
	again := NewStore(dir)
	if len(again.phones) != 1 || again.phones[0].Devices[0].Kind != "tablet" {
		t.Fatalf("not persisted: %+v", again.phones)
	}
}

func TestOrderMergeKeepsAbsentBatteries(t *testing.T) {
	c := loadCustomization(t.TempDir() + "/c.json")
	c.setOrder("bluetooth", []string{"a", "b", "c", "d"})
	// "b" is switched off; the user moves "d" to the top.
	c.setOrder("bluetooth", []string{"d", "a", "c"})
	if got, want := c.Orders["bluetooth"], []string{"d", "a", "b", "c"}; !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v want %v", got, want)
	}
	idx := c.sortKeys("bluetooth", []string{"new", "c", "a"})
	if got := []int{idx[0], idx[1], idx[2]}; !reflect.DeepEqual(got, []int{2, 1, 0}) {
		t.Fatalf("sort: %v", got)
	}
}

func TestRenameHideAndUIState(t *testing.T) {
	s := newTestStore(t)
	s.HandleReport(report("p1", "Test Phone", "phone", 15, false, 0, "Galaxy Buds2"), false)
	s.HandleReport(report("t1", "A Tablet", "tablet", 70, true, 9.5), false)
	s.Rename("Test Phone", "  My Phone ")
	s.SetHidden("Galaxy Buds2", true)
	s.SetOrder(listPhones, []string{"t1", "p1"})

	st := s.UIState()
	if len(st.Sections) != 2 || st.Sections[0].ID != "t1" || st.Sections[0].Title != "Tablet" {
		t.Fatalf("sections: %+v", st.Sections)
	}
	phone := st.Sections[1].Devices
	if phone[0].Name != "My Phone" || !phone[0].Renamed || !phone[0].Low {
		t.Fatalf("phone: %+v", phone[0])
	}
	if !phone[1].Hidden {
		t.Fatal("buds not hidden")
	}
	if w := st.Sections[0].Devices[0].Watts; w == nil || *w != "9.5 W" {
		t.Fatalf("tablet watts: %v", w)
	}
	// Renaming back to the reported name (or empty) clears it.
	s.Rename("Test Phone", "")
	if s.UIState().Sections[1].Devices[0].Renamed {
		t.Fatal("rename not cleared")
	}
	// Choices survive a restart.
	again := NewStore(s.dataDir)
	if !again.custom.isHidden("galaxy buds2") || again.custom.Orders[listPhones][0] != "t1" {
		t.Fatal("customisation not persisted")
	}
}

func TestWattsText(t *testing.T) {
	cases := map[float64]string{4.54: "4.5 W", 9.96: "10 W", 18.4: "18 W", 45: "45 W"}
	for w, want := range cases {
		if got := *wattsText(w); got != want {
			t.Errorf("%v: got %q want %q", w, got, want)
		}
	}
	if wattsText(0) != nil {
		t.Error("0 W shown")
	}
}

func TestTrustedNetworks(t *testing.T) {
	for ip, want := range map[string]bool{
		"127.0.0.1": true, "192.168.0.20": true, "10.0.0.5": true, "172.20.1.1": true,
		"100.101.102.103": true, "169.254.3.3": true, "fd7a:115c:a1e0::1": true, "fe80::1": true,
		"8.8.8.8": false, "100.200.1.1": false, "2001:4860::1": false,
	} {
		if got := isTrusted(net.ParseIP(ip)); got != want {
			t.Errorf("%s: got %v", ip, got)
		}
	}
}

func TestGuessKind(t *testing.T) {
	for name, want := range map[string]string{
		"WH-1000XM5": "headphones", "Galaxy Buds2 Pro": "earbuds", "MX Master 3S": "mouse",
		"MX Keys": "keyboard", "Xbox Wireless Controller": "controller", "Surface Pen": "pen", "Thing": "other",
	} {
		if got := guessKind(name); got != want {
			t.Errorf("%s: got %s want %s", name, got, want)
		}
	}
}

func TestTrayIconIsICO(t *testing.T) {
	ico := trayIcon(42, false, true, false)
	if len(ico) < 200 || ico[0] != 0 || ico[2] != 1 || ico[4] != 8 {
		t.Fatalf("bad ico header: % x", ico[:6])
	}
	if img := drawBattery(32, 50, false, true, false); img.At(8, 15) == img.At(0, 0) {
		t.Fatal("no fill drawn at 50%")
	}
}

func TestComputerNote(t *testing.T) {
	cases := []struct {
		c    Computer
		want string
	}{
		{Computer{HasBattery: true, Charging: true, MinutesToFull: 70}, "Charging · 1h 10m to full"},
		{Computer{HasBattery: true, MinutesLeft: 200}, "3h 20m left"},
		{Computer{HasBattery: true, PluggedIn: true, Percent: 100}, "Fully charged"},
		{Computer{}, "No battery · on mains power"},
	}
	for _, c := range cases {
		if got := computerNote(c.c); got != c.want {
			t.Errorf("got %q want %q", got, c.want)
		}
	}
}
