package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

// The voter itself: rqlite, started with exactly the devices the coordinator signed for (design section 6.3).

const certificateName = "cantrip-voter"

// The kernel stays in single-digit megabytes, so the store is told to give memory back early.
const storeMemoryLimit = "GOMEMLIMIT=24MiB"

type sidecar struct {
	dir, binary, listen string
	log                 func(string, ...any)

	mu         sync.Mutex
	generation int
	port       int
	password   string
	stop       chan struct{}
	done       chan struct{}
}

// certificate returns this voter's own certificate, made once. The key never leaves the folder.
func (s *sidecar) certificate() (string, error) {
	certFile, keyFile := filepath.Join(s.dir, "voter.crt"), filepath.Join(s.dir, "voter.key")
	if have, err := os.ReadFile(certFile); err == nil {
		if _, err := os.Stat(keyFile); err == nil {
			return string(have), nil
		}
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return "", err
	}
	serial, err := rand.Int(rand.Reader, big.NewInt(1<<62))
	if err != nil {
		return "", err
	}
	t := &x509.Certificate{SerialNumber: serial, Subject: pkix.Name{CommonName: certificateName}, DNSNames: []string{certificateName},
		NotBefore: time.Date(2020, 1, 1, 0, 0, 0, 0, time.UTC), NotAfter: time.Date(2049, 12, 31, 23, 59, 59, 0, time.UTC)}
	der, err := x509.CreateCertificate(rand.Reader, t, t, &key.PublicKey, key)
	if err != nil {
		return "", err
	}
	private, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		return "", err
	}
	if err := writePrivate(keyFile, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: private})); err != nil {
		return "", err
	}
	cert := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	return string(cert), writePrivate(certFile, cert)
}

// run starts the store for this plan, or again when the plan is another one. It returns at once.
func (s *sidecar) run(p voterPlan, me string) error {
	s.mu.Lock()
	same := s.stop != nil && s.generation == p.Generation
	s.mu.Unlock()
	if same {
		return nil
	}
	s.halt()
	port, err := freePort()
	if err != nil {
		return err
	}
	args, err := s.arguments(p, me, port)
	if err != nil {
		return err
	}
	stop, done := make(chan struct{}), make(chan struct{})
	s.mu.Lock()
	s.generation, s.port, s.password, s.stop, s.done = p.Generation, port, p.Password, stop, done
	s.mu.Unlock()
	s.endOrphan()
	go s.keep(args, stop, done)
	return nil
}

func (s *sidecar) pidFile() string { return filepath.Join(s.dir, "store.pid") }

// endOrphan ends a store that a witness before this one left behind when it was killed: "pid address" in store.pid.
// Only while something still listens at the address, so the number can't belong to another program by now.
func (s *sidecar) endOrphan() {
	b, err := os.ReadFile(s.pidFile())
	if err != nil {
		return
	}
	_ = os.Remove(s.pidFile())
	var pid int
	var address string
	if _, err := fmt.Sscan(string(b), &pid, &address); err != nil || pid < 2 || !listens(address) {
		return
	}
	s.log("ending the store an earlier run left behind")
	if p, err := os.FindProcess(pid); err == nil {
		_ = p.Kill()
	}
	for range 50 {
		if !listens(address) {
			return
		}
		time.Sleep(100 * time.Millisecond)
	}
}

func listens(address string) bool {
	c, err := net.DialTimeout("tcp", address, time.Second)
	if err != nil {
		return false
	}
	_ = c.Close()
	return true
}

func (s *sidecar) arguments(p voterPlan, me string, port int) ([]string, error) {
	var own voterNode
	var others, trusted []string
	for _, n := range p.Nodes {
		if n.ID == me {
			own = n
		} else {
			others = append(others, n.Address)
		}
		trusted = append(trusted, n.Cert)
	}
	_, ownPort, err := net.SplitHostPort(own.Address)
	if err != nil {
		return nil, fmt.Errorf("the plan has no usable address for this device")
	}
	auth, _ := json.Marshal([]map[string]any{{"username": "cantrip", "password": p.Password, "perms": []string{"all"}}})
	if err := writePrivate(filepath.Join(s.dir, "trusted.pem"), []byte(strings.Join(trusted, ""))); err != nil {
		return nil, err
	}
	if err := writePrivate(filepath.Join(s.dir, "auth.json"), auth); err != nil {
		return nil, err
	}
	listen := s.listen
	if listen == "" {
		listen = "0.0.0.0:" + ownPort
		if host, _, _ := net.SplitHostPort(own.Address); net.ParseIP(host).IsLoopback() {
			listen = own.Address
		}
	}
	f := func(name string) string { return filepath.Join(s.dir, name) }
	args := []string{"-node-id", me, "-http-addr", "127.0.0.1:" + strconv.Itoa(port), "-raft-addr", listen, "-raft-adv-addr", own.Address, "-auth", f("auth.json"), "-join-as", "cantrip",
		"-node-cert", f("voter.crt"), "-node-key", f("voter.key"), "-node-ca-cert", f("trusted.pem"), "-node-verify-client", "-node-verify-server-name", certificateName,
		"-raft-log-level", "WARN", "-join-interval", "2s", "-join-attempts", "1000000"}
	if p.Generation == 1 {
		args = append(args, "-bootstrap-expect", strconv.Itoa(len(p.Nodes)), "-bootstrap-expect-timeout", "10m", "-join", strings.Join(append(others, own.Address), ","))
	} else {
		args = append(args, "-join", strings.Join(others, ","))
	}
	return append(args, f("data")), nil
}

func (s *sidecar) keep(args []string, stop, done chan struct{}) {
	defer close(done)
	pause := time.Second
	for {
		c := exec.Command(s.binary, args...)
		c.Env = append(os.Environ(), storeMemoryLimit)
		c.Stdout, c.Stderr = io.Discard, &lastLines{log: s.log}
		began := time.Now()
		if err := c.Start(); err != nil {
			s.log("the store can't start: %v", err)
		} else {
			// With its -http-addr, which only this device reaches.
			_ = writePrivate(s.pidFile(), []byte(fmt.Sprintf("%d %s\n", c.Process.Pid, args[3])))
			ended := make(chan error, 1)
			go func() { ended <- c.Wait() }()
			select {
			case <-stop:
				end(c.Process)
				select {
				case <-ended:
				case <-time.After(10 * time.Second):
					_ = c.Process.Kill()
					<-ended
				}
				return
			case err := <-ended:
				s.log("the store ended (%v); starting it again", err)
			}
		}
		if time.Since(began) > time.Minute {
			pause = time.Second
		}
		select {
		case <-stop:
			return
		case <-time.After(pause):
		}
		pause = min(pause*2, 30*time.Second)
	}
}

func (s *sidecar) halt() {
	s.mu.Lock()
	stop, done := s.stop, s.done
	s.stop, s.done, s.generation = nil, nil, 0
	s.mu.Unlock()
	if stop != nil {
		close(stop)
		<-done
	}
}

// erase ends the store and removes everything it held.
func (s *sidecar) erase() {
	s.halt()
	for _, n := range []string{"data", "trusted.pem", "auth.json", "voter.crt", "voter.key", "store.pid"} {
		_ = os.RemoveAll(filepath.Join(s.dir, n))
	}
}

// state is what the coordinator is told: which plan runs, and whether the store has joined the others.
func (s *sidecar) state() (generation int, ready bool) {
	s.mu.Lock()
	generation, port, password := s.generation, s.port, s.password
	s.mu.Unlock()
	if generation == 0 {
		return 0, false
	}
	r, _ := http.NewRequest("GET", "http://127.0.0.1:"+strconv.Itoa(port)+"/readyz", nil)
	r.SetBasicAuth("cantrip", password)
	res, err := (&http.Client{Timeout: 1500 * time.Millisecond}).Do(r)
	if err != nil {
		return generation, false
	}
	_ = res.Body.Close()
	return generation, res.StatusCode == 200
}

// handOver passes the store's own lead on to the coordinator, if this voter has it: the voters elect any of themselves
// to order the writes, and losing that one stops them for some seconds. Only the one that has the part can pass it on.
func (s *sidecar) handOver(to string) (bool, error) {
	s.mu.Lock()
	generation, port, password := s.generation, s.port, s.password
	s.mu.Unlock()
	if generation == 0 || to == "" {
		return false, nil
	}
	ask := func(method, path string, body io.Reader) (*http.Response, error) {
		r, err := http.NewRequest(method, "http://127.0.0.1:"+strconv.Itoa(port)+path, body)
		if err != nil {
			return nil, err
		}
		r.SetBasicAuth("cantrip", password)
		return (&http.Client{Timeout: 2 * time.Second}).Do(r)
	}
	res, err := ask("GET", "/status", nil)
	if err != nil {
		return false, err
	}
	defer res.Body.Close()
	var said struct {
		Store struct {
			NodeID string `json:"node_id"`
			Leader struct {
				NodeID string `json:"node_id"`
			} `json:"leader"`
		} `json:"store"`
	}
	if err := json.NewDecoder(io.LimitReader(res.Body, 1<<20)).Decode(&said); err != nil {
		return false, err
	}
	if me := said.Store.NodeID; me == "" || me == to || said.Store.Leader.NodeID != me {
		return false, nil
	}
	body, _ := json.Marshal(map[string]string{"id": to})
	done, err := ask("POST", "/leader?wait&timeout=1500ms", strings.NewReader(string(body)))
	if err != nil {
		return false, err
	}
	defer done.Body.Close()
	if done.StatusCode != 200 {
		return false, fmt.Errorf("the store answered %d", done.StatusCode)
	}
	return true, nil
}

// lastLines passes on the store's own warnings, a line at a time and never more than one a second.
type lastLines struct {
	log  func(string, ...any)
	last time.Time
}

func (l *lastLines) Write(b []byte) (int, error) {
	if time.Since(l.last) > time.Second {
		l.last = time.Now()
		line, _, _ := strings.Cut(strings.TrimSpace(string(b)), "\n")
		l.log("store: %.200s", line)
	}
	return len(b), nil
}

func freePort() (int, error) {
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return 0, err
	}
	defer l.Close()
	return l.Addr().(*net.TCPAddr).Port, nil
}

func writePrivate(path string, data []byte) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	f, err := os.CreateTemp(filepath.Dir(path), ".new-*") // Made readable by its owner alone.
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	_, err = f.Write(data)
	if e := f.Close(); err == nil {
		err = e
	}
	if err != nil {
		return err
	}
	return os.Rename(f.Name(), path)
}
