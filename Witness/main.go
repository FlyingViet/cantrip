// cantrip-witness: a third vote for a cluster with two hosts (docs/distributed-control-plane.md, section 5.1).
package main

import (
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"syscall"
	"time"
)

var build = "dev" // -ldflags "-X main.build=..."

const usage = `usage: cantrip-witness <command>
  join <address>   ask the cluster at this https address to let this device vote
  run              vote; joins first when CANTRIP_JOIN_ADDRESS is set
  install          start it with this device (systemd, launchd or Task Scheduler)
  uninstall        stop that again; what it holds stays
  status           what this witness says about itself
  leave            erase its key and its copy of the cluster's records
Settings: CANTRIP_WITNESS_DIR (what it keeps), CANTRIP_WITNESS_ADDRESS (host:port where the other voters
reach it, default this device's address and port 7788), CANTRIP_WITNESS_LISTEN (default the same port),
CANTRIP_WITNESS_NAME, CANTRIP_WITNESS_PORT (its /health, default 7787), CANTRIP_JOIN_ADDRESS.`

func say(format string, args ...any) {
	fmt.Printf(time.Now().UTC().Format(time.RFC3339)+" "+format+"\n", args...)
}

func setting(name, otherwise string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	return otherwise
}

func folder() string {
	if d := os.Getenv("CANTRIP_WITNESS_DIR"); d != "" {
		return d
	}
	if runtime.GOOS == "linux" && os.Geteuid() == 0 {
		return "/var/lib/cantrip-witness"
	}
	if base, err := os.UserConfigDir(); err == nil {
		return filepath.Join(base, "cantrip-witness")
	}
	return "cantrip-witness-data"
}

// ownAddress is this device's address for the other voters: its Tailscale one before one on the local network.
func ownAddress() string {
	if a := os.Getenv("CANTRIP_WITNESS_ADDRESS"); a != "" {
		return a
	}
	local := ""
	addresses, _ := net.InterfaceAddrs()
	for _, a := range addresses {
		n, ok := a.(*net.IPNet)
		if !ok || n.IP.To4() == nil || n.IP.IsLoopback() || n.IP.IsLinkLocalUnicast() {
			continue
		}
		if four := n.IP.To4(); four[0] == 100 && four[1]&0xc0 == 64 { // Tailscale's own range
			return n.IP.String() + ":7788"
		}
		if local == "" && n.IP.IsPrivate() {
			local = n.IP.String() + ":7788"
		}
	}
	return local
}

func storeBinary() string {
	if b := os.Getenv("CANTRIP_STORE_BINARY"); b != "" {
		return b
	}
	name := "rqlited"
	if runtime.GOOS == "windows" {
		name += ".exe"
	}
	if own, err := os.Executable(); err == nil {
		if real, err := filepath.EvalSymlinks(own); err == nil {
			own = real
		}
		return filepath.Join(filepath.Dir(own), name)
	}
	return name
}

func joinAndWait(w *witness, address string) bool {
	host, _ := os.Hostname()
	code, err := w.join(address, setting("CANTRIP_WITNESS_NAME", host))
	if err != nil {
		say("couldn't ask to join: %v", err)
		return false
	}
	say("asked to join as a witness. Approve it on the main device.")
	if code != "" {
		say("confirmation code: %s", code)
	}
	for {
		state, err := w.answer()
		if state != "pending" {
			if err != nil {
				say("%v", err)
			}
			say("%s", state)
			return state == "admitted"
		}
		time.Sleep(3 * time.Second)
	}
}

func run(w *witness) int {
	if _, err := os.Stat(w.store.binary); err != nil {
		say("the store program is missing: %v", err)
		return 1
	}
	listener, err := net.Listen("tcp", setting("CANTRIP_WITNESS_HEALTH", ":"+setting("CANTRIP_WITNESS_PORT", "7787")))
	if err != nil {
		say("can't listen: %v", err)
		return 1
	}
	server := &http.Server{Handler: w, ReadHeaderTimeout: 5 * time.Second, MaxHeaderBytes: 16 << 10}
	go func() { _ = server.Serve(listener) }()
	quit := make(chan os.Signal, 1)
	signal.Notify(quit, os.Interrupt, syscall.SIGTERM)
	// Its vote doesn't wait for the coordinator: after a power cut that one may need it first.
	w.vote(w.membership())
	removed, last := w.file("removed"), ""
	pause := 2 * time.Second
	for {
		if w.membership() != nil {
			state := w.beat()
			if state == "removed" {
				_ = writePrivate(removed, []byte("removed\n"))
			}
			if state != last {
				say("%s", state)
			}
			last = state
			pause = 2 * time.Second
		} else if address := os.Getenv("CANTRIP_JOIN_ADDRESS"); address != "" {
			if _, err := os.Stat(removed); err != nil && !joinAndWait(w, address) {
				pause = min(pause*2, 5*time.Minute)
			}
		}
		select {
		case <-quit:
			w.store.halt()
			return 0
		case <-time.After(pause):
		}
	}
}

func main() {
	debug.SetGCPercent(50)
	debug.SetMemoryLimit(16 << 20)
	w := newWitness(folder(), ownAddress(), os.Getenv("CANTRIP_WITNESS_LISTEN"), storeBinary(), say)
	command, code := "", 0
	if len(os.Args) > 1 {
		command = os.Args[1]
	}
	switch {
	case command == "run":
		code = run(w)
	case command == "join" && len(os.Args) == 3:
		if !joinAndWait(w, os.Args[2]) {
			code = 1
		}
	case command == "status":
		out, _ := json.MarshalIndent(w.health(), "", "  ")
		fmt.Println(string(out))
	case command == "leave":
		w.erase()
		_ = os.Remove(w.file("removed"))
		fmt.Println("This witness forgot the cluster. Remove it there too: cantrip cluster remove <device>.")
	case command == "install" || command == "uninstall":
		if err := service(command == "install", w.dir); err != nil {
			fmt.Fprintln(os.Stderr, err)
			code = 1
		}
	case command == "version":
		fmt.Println(build)
	default:
		fmt.Fprintln(os.Stderr, usage)
		code = 1
	}
	os.Exit(code)
}
