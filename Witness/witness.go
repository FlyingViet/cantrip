package main

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

// A witness votes in the cluster's store and does nothing else (design section 5.1). It has no way to run work,
// to coordinate or to open a secret: what asks for that is refused, whoever sends it.

type membership struct {
	Address          string            `json:"address"`
	ClusterID        string            `json:"clusterId"`
	ClusterName      string            `json:"clusterName"`
	DeviceID         string            `json:"deviceId"`
	Leader           string            `json:"leader"`
	LeaderKey        string            `json:"leaderKey"`
	CoordinatorEpoch int               `json:"coordinatorEpoch"`
	Candidates       []candidate       `json:"candidates"`
	Followed         map[string]string `json:"followed"`
	Revoked          []string          `json:"revoked"`
	State            string            `json:"state"`
	Epoch            int               `json:"epoch"`
	Plan             *voterPlan        `json:"plan,omitempty"`
}

type candidate struct {
	ID      string `json:"id"`
	Key     string `json:"key"`
	Name    string `json:"name"`
	Address string `json:"address"`
}

type pending struct {
	Address   string `json:"address"`
	RequestID string `json:"requestId"`
	DeviceID  string `json:"deviceId"`
	Asked     int64  `json:"asked"`
}

type witness struct {
	dir     string
	address string // Where the other voters reach this one's store, host:port.
	http    *http.Client
	store   *sidecar
	log     func(string, ...any)

	mu      sync.Mutex
	key     ed25519.PrivateKey
	misses  int
	lostAt  time.Time
	refused string // What was last refused, for `status`.
	beats   int    // The probe goes with the first one, when asked for, and about once a minute.
	online  bool
}

func newWitness(dir, address, listen, binary string, log func(string, ...any)) *witness {
	return &witness{dir: dir, address: address, log: log, http: &http.Client{Timeout: 10 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }},
		store: &sidecar{dir: filepath.Join(dir, "store"), binary: binary, listen: listen, log: log}}
}

func (w *witness) file(name string) string { return filepath.Join(w.dir, name) }

func readJSON[T any](path string) *T {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	v := new(T)
	if json.Unmarshal(data, v) != nil {
		return nil
	}
	return v
}

func writeJSON(path string, v any) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return writePrivate(path, data)
}

func (w *witness) membership() *membership { return readJSON[membership](w.file("membership.json")) }

func (w *witness) deviceKey() (ed25519.PrivateKey, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.key != nil {
		return w.key, nil
	}
	if have := readJSON[struct {
		Seed string `json:"seed"`
	}](w.file("device-key.json")); have != nil {
		if seed, err := base64.StdEncoding.DecodeString(have.Seed); err == nil && len(seed) == ed25519.SeedSize {
			w.key = ed25519.NewKeyFromSeed(seed)
			return w.key, nil
		}
		return nil, errors.New("this witness's key file is damaged; run `cantrip-witness leave`, then join again")
	}
	_, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	if err := writeJSON(w.file("device-key.json"), map[string]string{"seed": base64.StdEncoding.EncodeToString(key.Seed())}); err != nil {
		return nil, err
	}
	w.key = key
	return key, nil
}

func publicText(key ed25519.PrivateKey) string {
	return base64.StdEncoding.EncodeToString(key.Public().(ed25519.PublicKey))
}

// checkAddress allows an encrypted address, or this device itself.
func checkAddress(text string) (string, error) {
	text = strings.Trim(text, " /")
	if !strings.Contains(text, "://") {
		text = "https://" + text
	}
	u, err := url.Parse(text)
	if err != nil || u.Hostname() == "" || u.User != nil || u.RawQuery != "" || u.Scheme != "https" && !(u.Scheme == "http" && (u.Hostname() == "localhost" || net.ParseIP(u.Hostname()).IsLoopback())) {
		return "", errors.New("use the main device's https address, such as https://desk-a.example.ts.net")
	}
	return text, nil
}

func nonceText() string {
	b := make([]byte, 16)
	_, _ = rand.Read(b)
	return base64.StdEncoding.EncodeToString(b)
}

// ask sends one request; signed when device is set. The answer is read up to 8 MB.
func (w *witness) ask(address, method, path string, body any, device string, out any) (int, error) {
	var data []byte
	if body != nil {
		var err error
		if data, err = json.Marshal(body); err != nil {
			return 0, err
		}
	}
	r, err := http.NewRequest(method, address+path, bytes.NewReader(data))
	if err != nil {
		return 0, err
	}
	r.Header.Set("content-type", "application/json")
	if device != "" {
		key, err := w.deviceKey()
		if err != nil {
			return 0, err
		}
		ts, nonce := time.Now().UnixMilli(), nonceText()
		text, err := requestText(device, method, path, ts, nonce, string(data))
		if err != nil {
			return 0, err
		}
		r.Header.Set("x-cantrip-device", device)
		r.Header.Set("x-cantrip-ts", strconv.FormatInt(ts, 10))
		r.Header.Set("x-cantrip-nonce", nonce)
		r.Header.Set("x-cantrip-signature", base64.StdEncoding.EncodeToString(ed25519.Sign(key, []byte(text))))
	}
	res, err := w.http.Do(r)
	if err != nil {
		return 0, err
	}
	defer res.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(res.Body, 8<<20))
	if err != nil {
		return 0, err
	}
	if err := json.Unmarshal(raw, out); err != nil {
		return res.StatusCode, errors.New("the answer made no sense")
	}
	return res.StatusCode, nil
}

var unsafeID = regexp.MustCompile(`[^a-z0-9._-]+`)

func deviceID(name string) string {
	id := strings.Trim(unsafeID.ReplaceAllString(strings.ToLower(name), "-"), "-")
	if id = id[:min(len(id), 64)]; id == "" {
		return "witness"
	}
	return id
}

// join asks the main device to let this one vote. The owner approves it there; the code is what they compare.
func (w *witness) join(address, name string) (code string, err error) {
	if w.membership() != nil {
		return "", errors.New("this witness already belongs to a cluster; run `cantrip-witness leave` first")
	}
	if address, err = checkAddress(address); err != nil {
		return "", err
	}
	key, err := w.deviceKey()
	if err != nil {
		return "", err
	}
	id := deviceID(name)
	var out struct {
		RequestID string  `json:"requestId"`
		Code      *string `json:"code"`
		Error     string  `json:"error"`
	}
	status, err := w.ask(address, "POST", "/cluster/v1/join", map[string]any{"deviceId": id, "name": name, "publicKey": publicText(key), "tier": witnessTier,
		"roles": []string{voterRole}, "nonce": nonceText(), "protocol": protocolVersion}, "", &out)
	if err != nil {
		return "", err
	}
	if status != 202 || out.RequestID == "" {
		return "", fmt.Errorf("the main device didn't take the request: %s (%d)", out.Error, status)
	}
	if out.Code != nil {
		code = *out.Code
	}
	return code, writeJSON(w.file("pending-join.json"), pending{address, out.RequestID, id, time.Now().UnixMilli()})
}

// answer asks how the owner decided: "pending", "admitted", "refused" or "expired".
func (w *witness) answer() (string, error) {
	p := readJSON[pending](w.file("pending-join.json"))
	if p == nil {
		if w.membership() != nil {
			return "admitted", nil
		}
		return "expired", nil
	}
	var out struct {
		State  string `json:"state"`
		Device *struct {
			Roles []string `json:"roles"`
			Tier  string   `json:"tier"`
		} `json:"device"`
		ClusterID       string `json:"clusterId"`
		ClusterName     string `json:"clusterName"`
		Epoch           int    `json:"epoch"`
		Coordinator     string `json:"coordinator"`
		CoordinatorName string `json:"coordinatorName"`
		CoordinatorKey  string `json:"coordinatorKey"`
	}
	if _, err := w.ask(p.Address, "GET", "/cluster/v1/join/"+url.PathEscape(p.RequestID), nil, "", &out); err != nil {
		return "pending", err
	}
	state := out.State
	if state == "" {
		state = "expired"
	}
	if state == "pending" {
		if time.Now().UnixMilli()-p.Asked < 5*60_000 {
			return state, nil
		}
		state = "expired"
	}
	if state == "admitted" {
		if out.Device == nil || out.Device.Tier != witnessTier || !slices.Equal(out.Device.Roles, []string{voterRole}) || out.ClusterID == "" || out.CoordinatorKey == "" {
			_ = os.Remove(w.file("pending-join.json"))
			return "refused", errors.New("the main device admitted this one as something other than a witness, so it didn't join")
		}
		m := membership{Address: p.Address, ClusterID: out.ClusterID, ClusterName: out.ClusterName, DeviceID: p.DeviceID, Leader: out.Coordinator, LeaderKey: out.CoordinatorKey, State: "ready", Epoch: out.Epoch}
		if err := writeJSON(w.file("membership.json"), m); err != nil {
			return "pending", err
		}
	}
	return state, os.Remove(w.file("pending-join.json"))
}

type heartbeat struct {
	Epoch            int         `json:"epoch"`
	State            string      `json:"state"`
	Roles            []string    `json:"roles"`
	Revoked          []string    `json:"revoked"`
	Coordinator      string      `json:"coordinator"`
	CoordinatorEpoch int         `json:"coordinatorEpoch"`
	Successors       []candidate `json:"successors"`
	ClusterName      string      `json:"clusterName"`
	Code             string      `json:"code"`
	Probe            bool        `json:"probe"`
	Store            *struct {
		Offer bool       `json:"offer"`
		Off   bool       `json:"off"`
		Plan  *voterPlan `json:"plan"`
	} `json:"store"`
	// None of these is for a witness.
	Commands []json.RawMessage          `json:"commands"`
	Services map[string]json.RawMessage `json:"services"`
	Upgrade  json.RawMessage            `json:"upgrade"`
	Secrets  []struct {
		Name string `json:"name"`
	} `json:"secrets"`
}

func (w *witness) refuse(format string, args ...any) {
	line := fmt.Sprintf(format, args...)
	w.mu.Lock()
	new := w.refused != line
	w.refused = line
	w.mu.Unlock()
	if new {
		w.log("refused: %s", line)
	}
}

// beat is one heartbeat: "ok", "removed", "unreachable" or "not-member".
func (w *witness) beat() string {
	out := w.exchange()
	switch out {
	case "ok":
		w.misses, w.lostAt = 0, time.Time{}
	case "unreachable":
		if w.followNext() {
			out = w.exchange()
		}
	}
	w.mu.Lock()
	w.online = out == "ok"
	w.mu.Unlock()
	return out
}

func (w *witness) report() map[string]any {
	generation, ready := w.store.state()
	said := map[string]any{"generation": generation, "ready": ready}
	if m := w.membership(); m != nil {
		if cert, err := w.store.certificate(); err == nil && w.address != "" {
			said["node"] = voterNode{m.DeviceID, w.address, cert}
		}
	}
	return said
}

func (w *witness) exchange() string {
	m := w.membership()
	if m == nil {
		return "not-member"
	}
	said := map[string]any{"store": w.report()}
	details := map[string]any{"os": runtime.GOOS, "arch": runtime.GOARCH, "build": build, "cores": runtime.NumCPU()}
	if w.address == "" {
		details["pendingManualSteps"] = []string{"Set CANTRIP_WITNESS_ADDRESS to host:port where the other voters reach this device"}
	}
	if w.beats%30 == 0 {
		said["probe"] = map[string]any{"protocol": protocolVersion, "capabilities": []string{voterRole}, "details": details}
	}
	var out heartbeat
	status, err := w.ask(m.Address, "POST", "/cluster/v1/heartbeat", said, m.DeviceID, &out)
	if err != nil {
		return "unreachable"
	}
	if status == 401 && out.Code == "revoked" {
		w.erase()
		return "removed"
	}
	if status != 200 {
		return "unreachable"
	}
	if len(out.Commands) > 0 || len(out.Services) > 0 || len(out.Upgrade) > 0 && string(out.Upgrade) != "null" || len(out.Secrets) > 0 {
		w.refuse("%s sent work or a secret; a witness only votes", out.Coordinator)
	}
	for _, r := range out.Roles {
		if r != voterRole {
			w.refuse("%s gave this device the role %.40q; a witness only votes", out.Coordinator, r)
		}
	}
	w.beats++
	if out.Probe {
		w.beats = 0
	}
	before, _ := json.Marshal(m)
	m.Epoch, m.State = out.Epoch, out.State
	if out.ClusterName != "" {
		m.ClusterName = out.ClusterName
	}
	if out.CoordinatorEpoch > 0 {
		m.CoordinatorEpoch, m.Candidates = out.CoordinatorEpoch, out.Successors
	}
	for _, key := range out.Revoked {
		if !slices.Contains(m.Revoked, key) {
			m.Revoked = append(m.Revoked, key)
		}
	}
	if s := out.Store; s != nil {
		switch {
		case s.Plan != nil:
			if why := w.planRefusal(*s.Plan, m); why != "" {
				w.refuse("a list of voters from %s: %s", out.Coordinator, why)
			} else {
				m.Plan = s.Plan
			}
		case s.Off:
			if m.Plan != nil {
				w.log("the cluster goes on without this voter; its store is erased")
			}
			m.Plan = nil
			w.store.erase()
		}
	}
	if after, _ := json.Marshal(m); !bytes.Equal(before, after) {
		if err := writeJSON(w.file("membership.json"), m); err != nil {
			w.log("can't save: %v", err)
		}
	}
	w.vote(m)
	// Only now that the coordinator has answered: one that is gone couldn't take it.
	if m.Plan != nil && w.beats%3 == 0 {
		if done, err := w.store.handOver(m.Leader); err != nil {
			w.log("the store can't be handed to %s: %v", m.Leader, err)
		} else if done {
			w.log("%s leads the store from now on", m.Leader)
		}
	}
	return "ok"
}

// vote keeps the store running for the plan this device has. A coordinator that is away changes nothing about it.
func (w *witness) vote(m *membership) {
	if m == nil || m.Plan == nil {
		return
	}
	if err := w.store.run(*m.Plan, m.DeviceID); err != nil {
		w.log("the store can't start: %v", err)
	}
}

func (w *witness) planRefusal(p voterPlan, m *membership) string {
	cert, err := w.store.certificate()
	if err != nil {
		return err.Error()
	}
	return p.refusal(m.ClusterID, m.Leader, m.LeaderKey, m.DeviceID, cert, m.Plan)
}

// followNext asks the others that may coordinate, after a few misses, and follows one that proves it does.
func (w *witness) followNext() bool {
	w.misses++
	if w.lostAt.IsZero() {
		w.lostAt = time.Now()
	}
	m := w.membership()
	if w.misses < 3 && time.Since(w.lostAt) < 6*time.Second || m == nil {
		return false
	}
	trusted := map[string]string{m.Leader: m.LeaderKey}
	for id, key := range m.Followed {
		if id != m.Leader {
			trusted[id] = key
		}
	}
	for _, c := range m.Candidates {
		address, err := checkAddress(c.Address)
		if err != nil || c.ID == m.DeviceID || c.ID == m.Leader {
			continue
		}
		var claim leaderClaim
		nonce := strings.ToLower(rand.Text())
		if status, err := w.ask(address, "GET", "/cluster/v1/leader/"+nonce, nil, "", &claim); err != nil || status != 200 {
			continue
		}
		if why := claim.refusal(m.ClusterID, nonce, rank{max(m.CoordinatorEpoch, 1), m.Leader}, trusted, m.Revoked); why != "" {
			w.refuse("%s says it coordinates, but %s", c.ID, why)
			continue
		}
		if claim.Holder != c.ID || claim.PublicKey != c.Key {
			continue
		}
		old := candidate{m.Leader, m.LeaderKey, m.Leader, m.Address}
		m.Followed, m.Address, m.Leader, m.LeaderKey, m.CoordinatorEpoch = trusted, address, claim.Holder, claim.PublicKey, claim.Epoch
		m.Candidates = append(slices.DeleteFunc(m.Candidates, func(x candidate) bool { return x.ID == c.ID }), old)
		if err := writeJSON(w.file("membership.json"), m); err != nil {
			w.log("can't save: %v", err)
			return false
		}
		w.log("%s is gone; following %s, epoch %d", old.ID, claim.Holder, claim.Epoch)
		w.misses, w.lostAt, w.beats = 0, time.Time{}, 0
		return true
	}
	return false
}

// erase removes the key and everything the cluster gave this device.
func (w *witness) erase() {
	w.store.erase()
	w.mu.Lock()
	defer w.mu.Unlock()
	w.key = nil
	for _, n := range []string{"membership.json", "pending-join.json", "device-key.json", "store"} {
		_ = os.RemoveAll(w.file(n))
	}
}

func (w *witness) health() map[string]any {
	out := map[string]any{"status": "ok", "host": "cantrip-witness", "tier": witnessTier, "protocol": protocolVersion, "build": build, "state": "not-joined", "roles": []string{}}
	m := w.membership()
	if m == nil {
		return out
	}
	generation, ready := w.store.state()
	w.mu.Lock()
	defer w.mu.Unlock()
	out["state"], out["roles"], out["clusterId"], out["leader"], out["online"] = m.State, []string{voterRole}, m.ClusterID, m.Leader, w.online
	out["store"] = map[string]any{"generation": generation, "ready": ready}
	// It never has any: nothing is sealed to a witness, and no route here takes work.
	out["secretNames"], out["refused"] = []string{}, w.refused
	return out
}

// ServeHTTP answers /health. Work and membership messages have no route: they get the reason.
func (w *witness) ServeHTTP(rw http.ResponseWriter, r *http.Request) {
	status, body := 404, map[string]any{"error": "not found"}
	switch {
	case r.Method == "GET" && (r.URL.Path == "/health" || r.URL.Path == "/"):
		status, body = 200, w.health()
	case strings.HasPrefix(r.URL.Path, "/cluster/") || strings.HasPrefix(r.URL.Path, "/api/"):
		status, body = 403, map[string]any{"error": "A witness only votes. It takes no work, no roles and no secrets.", "code": "witness-only"}
	}
	rw.Header().Set("content-type", "application/json")
	rw.WriteHeader(status)
	_ = json.NewEncoder(rw).Encode(body)
}
