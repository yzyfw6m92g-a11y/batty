//go:build !windows

package main

// Batron is a Windows app; on other systems `go run . -preview` serves its panel with sample
// data at http://127.0.0.1:47830, plus the phone server on -port, to try the shared code.

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
)

type previewUI struct{}

func (previewUI) Update()         {}
func (previewUI) Resize(int, int) {}
func (previewUI) ClosePanel()     {}
func (previewUI) Quit()           { os.Exit(0) }

func main() {
	port := flag.Int("port", 47899, "phone server port (47821 is the real one)")
	ui := flag.Int("ui", 47830, "preview page port")
	dir := flag.String("data", filepath.Join(os.TempDir(), "batron-preview"), "data folder")
	desktop := flag.Bool("desktop", false, "preview a PC without a battery (the power card)")
	flag.StringVar(&previewReadings, "readings", "", "with -desktop: a file from Batron.exe --dump-readings")
	macAddr := flag.String("mac", "", "read the Mac's battery from this address (host:port) instead of searching")
	flag.Parse()
	if *desktop {
		sampleComputer = Computer{Name: "Studio Desktop", PluggedIn: true, MinutesLeft: -1, MinutesToFull: -1}
	}

	store := NewStore(*dir)
	server := NewServer(store, *port)
	if err := server.Start(); err != nil {
		log.Fatal(err)
	}
	app := NewApp(store, server)
	app.ui = previewUI{}
	app.Run(*port, false)
	if *macAddr != "" {
		if m := macFrom(*macAddr); m != nil {
			store.SetMac(m)
		}
	}

	mux := http.NewServeMux()
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		_, _ = io.WriteString(w, panelHTML)
	})
	mux.HandleFunc("/api", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Action  string          `json:"action"`
			Payload json.RawMessage `json:"payload"`
		}
		body, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(body, &req)
		_, _ = io.WriteString(w, app.Handle(req.Action, string(req.Payload)))
	})
	fmt.Printf("panel: http://127.0.0.1:%d  phone server: :%d  data: %s\n", *ui, *port, *dir)
	log.Fatal(http.ListenAndServe(fmt.Sprintf("127.0.0.1:%d", *ui), mux))
}
