package main

import (
	"io"
	"net"
	"net/http"
	"strconv"
	"sync"
	"time"
)

// defaultPort is the port phones look for (the Mac app uses the same one).
const defaultPort = 47821

// Server is the small HTTP server phones and tablets talk to. They find it over mDNS
// (_batterybar._tcp), POST their battery to /report and get every other battery back.
// Only home networks, Tailscale and this PC itself may connect.
type Server struct {
	store *Store
	port  int

	// Loopback only: a second copy of Batron asks the running one to show its panel, or to quit
	// so a newer version can replace it.
	onShow func()
	onQuit func()

	mu      sync.Mutex
	waiting map[chan bool]struct{}
}

func NewServer(store *Store, port int) *Server {
	return &Server{store: store, port: port, waiting: map[chan bool]struct{}{}}
}

func (s *Server) Start() error {
	ln, err := net.Listen("tcp", ":"+strconv.Itoa(s.port))
	if err != nil {
		return err
	}
	srv := &http.Server{Handler: s, ReadHeaderTimeout: 15 * time.Second, IdleTimeout: 60 * time.Second}
	go func() { _ = srv.Serve(ln) }()
	return nil
}

// WakePhones answers every waiting GET /wait with "report now".
func (s *Server) WakePhones() {
	s.mu.Lock()
	for ch := range s.waiting {
		select {
		case ch <- true:
		default:
		}
	}
	s.waiting = map[chan bool]struct{}{}
	s.mu.Unlock()
}

func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	ip := remoteIP(r.RemoteAddr)
	if ip == nil || !isTrusted(ip) {
		http.Error(w, "{}", http.StatusForbidden)
		return
	}
	reply := func(body []byte) {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Connection", "close")
		_, _ = w.Write(body)
	}
	switch {
	case r.Method == http.MethodPost && r.URL.Path == "/report":
		body, err := io.ReadAll(io.LimitReader(r.Body, 1<<20))
		if err != nil {
			http.Error(w, "{}", http.StatusBadRequest)
			return
		}
		reply(s.store.HandleReport(body, isTailscale(ip)))
	case r.Method == http.MethodGet && r.URL.Path == "/status":
		reply(s.store.StatusJSON())
	case r.Method == http.MethodGet && r.URL.Path == "/wait":
		s.hold(w, r)
	case r.Method == http.MethodPost && r.URL.Path == "/refresh" && ip.IsLoopback():
		go s.store.Refresh()
		reply([]byte(`{"ok":true}`))
	case r.Method == http.MethodPost && r.URL.Path == "/show" && ip.IsLoopback():
		if s.onShow != nil {
			s.onShow()
		}
		reply([]byte(`{"ok":true}`))
	case r.Method == http.MethodPost && r.URL.Path == "/quit" && ip.IsLoopback():
		reply([]byte(`{"ok":true}`))
		if s.onQuit != nil {
			go s.onQuit()
		}
	default:
		http.Error(w, "{}", http.StatusNotFound)
	}
}

// hold keeps a phone's GET /wait open until the panel asks for fresh numbers (or the hold
// runs out, and the phone asks again). Phones ask for the hold they want with ?hold=N.
func (s *Server) hold(w http.ResponseWriter, r *http.Request) {
	seconds := 240
	if v, err := strconv.Atoi(r.URL.Query().Get("hold")); err == nil {
		seconds = min(max(v, 60), 900)
	}
	ch := make(chan bool, 1)
	s.mu.Lock()
	s.waiting[ch] = struct{}{}
	s.mu.Unlock()
	defer func() {
		s.mu.Lock()
		delete(s.waiting, ch)
		s.mu.Unlock()
	}()
	w.Header().Set("Content-Type", "application/json")
	select {
	case <-ch:
		_, _ = w.Write([]byte(`{"report":true}`))
	case <-time.After(time.Duration(seconds) * time.Second):
		_, _ = w.Write([]byte(`{"report":false}`))
	case <-r.Context().Done():
	}
}

func remoteIP(addr string) net.IP {
	host, _, err := net.SplitHostPort(addr)
	if err != nil {
		return nil
	}
	return net.ParseIP(host)
}

var tailscaleNet = &net.IPNet{IP: net.IPv4(100, 64, 0, 0), Mask: net.CIDRMask(10, 32)}

func isTailscale(ip net.IP) bool {
	if v4 := ip.To4(); v4 != nil {
		return tailscaleNet.Contains(v4)
	}
	return len(ip) == 16 && ip[0] == 0xfd && ip[1] == 0x7a && ip[2] == 0x11 && ip[3] == 0x5c
}

// isTrusted: this PC, private home networks, link-local, and Tailscale. Never the internet.
func isTrusted(ip net.IP) bool {
	if ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast() || isTailscale(ip) {
		return true
	}
	return false
}
