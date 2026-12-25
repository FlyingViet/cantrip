package main

import (
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"
)

func seeded(n byte) ed25519.PrivateKey {
	seed := make([]byte, 32)
	for i := range seed {
		seed[i] = n
	}
	return ed25519.NewKeyFromSeed(seed)
}

func signed(key ed25519.PrivateKey, text string, err error) string {
	if err != nil {
		panic(err)
	}
	return base64.StdEncoding.EncodeToString(ed25519.Sign(key, []byte(text)))
}

func fixture(t *testing.T, name string, out any) {
	data, err := os.ReadFile(filepath.Join("..", "Tests", "Fixtures", "cluster", name))
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, out); err != nil {
		t.Fatal(err)
	}
}

func TestHash(t *testing.T) {
	// The first two are b2sum -l 256; the lengths around a block's edge are checked against libsodium in TestVoterFixture.
	for text, want := range map[string]string{
		"":    "0e5751c026e543b2e8ab2eb06099daa1d1e5df47778f7787faab45cdf12fe3a8",
		"abc": "bddd813c634239723171ef3fee98579b94964e3bb1cb3e427262c8c068d52319",
	} {
		if got := hashHex(text); got != want {
			t.Errorf("%q: %s", text, got)
		}
	}
}

// Which lists of voters both hosts take, and the hash around the edges of its blocks.
func TestVoterFixture(t *testing.T) {
	var f struct {
		Hashes []struct {
			Length  int
			Blake2b string
		}
		Lists struct {
			ClusterID string
			Leader    struct{ ID, Key string }
			Mine      voterNode
			Cases     []struct {
				Name    string
				Plan    voterPlan
				Current *voterPlan
				Refusal string
			}
		}
		Nodes []struct {
			Node  voterNode
			Valid bool
		}
	}
	fixture(t, "voters.json", &f)
	if len(f.Hashes) < 9 || len(f.Lists.Cases) < 15 || len(f.Nodes) < 14 {
		t.Fatal("the fixture is not whole")
	}
	for _, h := range f.Hashes {
		if got := hashHex(strings.Repeat("a", h.Length)); got != h.Blake2b {
			t.Errorf("%d letters: %s", h.Length, got)
		}
	}
	l := f.Lists
	for _, c := range l.Cases {
		if got := c.Plan.refusal(l.ClusterID, l.Leader.ID, l.Leader.Key, l.Mine.ID, l.Mine.Cert, c.Current); got != c.Refusal {
			t.Errorf("%s: %q, not %q", c.Name, got, c.Refusal)
		}
	}
	for _, n := range f.Nodes {
		if n.Node.valid() != n.Valid {
			t.Errorf("%q: %v", n.Node.ID, !n.Valid)
		}
	}
}

// The claim both hosts agree on, and everything a witness must refuse about one.
func TestFollowsOnlyWhomAnOwnerLetCoordinate(t *testing.T) {
	var made struct {
		Claim leaderClaim `json:"claim"`
	}
	fixture(t, "standby.json", &made)
	trusted := map[string]string{"desk-a": publicText(seeded(1))}
	said := func(c leaderClaim, now rank, nonce string, revoked ...string) string {
		return c.refusal("cluster-1", nonce, now, trusted, revoked)
	}
	old := rank{1, "desk-a"}
	if why := said(made.Claim, old, "q"); why != "" {
		t.Fatal(why)
	}
	other := made.Claim
	other.Epoch = 9
	forged := other
	forged.Holder, forged.PublicKey = "desk-c", publicText(seeded(3))
	text, err := leaderText(forged)
	forged.Signature = signed(seeded(3), text, err)
	for name, why := range map[string]string{
		"another question": said(made.Claim, old, "z"),
		"removed":          said(made.Claim, old, "q", publicText(seeded(2))),
		"not newer":        said(made.Claim, rank{2, "desk-b"}, "q"),
		"changed":          said(other, old, "q"),
		"no grant":         said(forged, old, "q"),
		"another cluster":  made.Claim.refusal("cluster-2", "q", old, trusted, nil),
	} {
		if why == "" {
			t.Errorf("%s: accepted", name)
		}
	}
}

// desk is a main device: it admits the witness and says what the test wants in each heartbeat.
type desk struct {
	t      *testing.T
	key    ed25519.PrivateKey
	id     string
	device map[string]any
	reply  map[string]any
	said   map[string]any
	claim  func(nonce string) *leaderClaim
	gone   bool
	*httptest.Server
}

func newDesk(t *testing.T, id string, n byte) *desk {
	d := &desk{t: t, key: seeded(n), id: id, device: map[string]any{"id": "pi", "tier": "witness", "roles": []string{"voter"}}, reply: map[string]any{}}
	d.Server = httptest.NewServer(d)
	t.Cleanup(d.Close)
	return d
}

func (d *desk) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	status, out := 200, map[string]any{}
	path := strings.TrimPrefix(r.URL.Path, "/cluster/v1/")
	switch {
	case d.gone:
		status = 502
	case path == "join":
		status, out = 202, map[string]any{"requestId": "r-1", "code": "123-456"}
	case strings.HasPrefix(path, "join/"):
		out = map[string]any{"state": "admitted", "device": d.device, "clusterId": "cluster-1", "clusterName": "Test", "epoch": 2, "coordinator": d.id, "coordinatorName": d.id, "coordinatorKey": publicText(d.key)}
	case strings.HasPrefix(path, "leader/") && d.claim != nil:
		_ = json.NewEncoder(w).Encode(d.claim(strings.TrimPrefix(path, "leader/")))
		return
	case path == "heartbeat":
		body, _ := io.ReadAll(r.Body)
		d.said = map[string]any{}
		_ = json.Unmarshal(body, &d.said)
		out = map[string]any{"epoch": 3, "state": "ready", "roles": []string{"voter"}, "coordinator": d.id, "coordinatorEpoch": 1, "revoked": []string{}, "successors": []any{}}
		for k, v := range d.reply {
			if out[k] = v; k == "status" {
				status = v.(int)
			}
		}
	default:
		status = 404
	}
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(out)
}

func joined(t *testing.T, d *desk) *witness {
	w := newWitness(t.TempDir(), "127.0.0.1:1", "", "/nonexistent/rqlited", t.Logf)
	t.Cleanup(w.store.halt)
	if code, err := w.join(d.URL, "Pi"); err != nil || code != "123-456" {
		t.Fatal(code, err)
	}
	if state, err := w.answer(); state != "admitted" || err != nil {
		t.Fatal(state, err)
	}
	return w
}

func (d *desk) plan(generation int, nodes ...voterNode) *voterPlan {
	p := &voterPlan{Generation: generation, Nodes: nodes, Password: "p", SignerID: d.id}
	text, err := planText(*p, "cluster-1")
	p.Signature = signed(d.key, text, err)
	return p
}

func TestJoinsOnlyAsAWitness(t *testing.T) {
	d := newDesk(t, "desk-a", 1)
	d.device["roles"] = []string{"voter", "executor"}
	w := newWitness(t.TempDir(), "127.0.0.1:1", "", "", t.Logf)
	if _, err := w.join(d.URL, "Pi"); err != nil {
		t.Fatal(err)
	}
	if state, err := w.answer(); state != "refused" || err == nil || w.membership() != nil {
		t.Fatal(state, err)
	}
	if _, err := w.join("http://desk-a.example", "Pi"); err == nil {
		t.Fatal("an unencrypted address was taken")
	}
}

func TestRefusesWorkRolesAndSecrets(t *testing.T) {
	d := newDesk(t, "desk-a", 1)
	w := joined(t, d)
	for name, reply := range map[string]map[string]any{
		"role":     {"roles": []string{"voter", "coordinator"}},
		"command":  {"commands": []any{map[string]any{"id": "1", "action": "run"}}},
		"service":  {"services": map[string]any{"builds": 1}},
		"secret":   {"secrets": []any{map[string]any{"name": "token", "version": 1}}},
		"upgrade":  {"upgrade": map[string]any{"digest": "x"}},
		"unsigned": {"store": map[string]any{"plan": voterPlan{Generation: 1, SignerID: "desk-a"}}},
	} {
		w.refused, d.reply = "", reply
		if out := w.beat(); out != "ok" || w.refused == "" {
			t.Errorf("%s: %s, refused %q", name, out, w.refused)
		}
		if m := w.membership(); m.Plan != nil {
			t.Errorf("%s: a plan was taken", name)
		}
	}
	h := w.health()
	if !slices.Equal(h["roles"].([]string), []string{"voter"}) || len(h["secretNames"].([]string)) != 0 {
		t.Error(h)
	}
	for _, path := range []string{"/cluster/v1/place", "/cluster/v1/join", "/api/sessions"} {
		r := httptest.NewRecorder()
		w.ServeHTTP(r, httptest.NewRequest("POST", path, strings.NewReader("{}")))
		if r.Code != 403 || !strings.Contains(r.Body.String(), "witness-only") {
			t.Error(path, r.Code, r.Body)
		}
	}
	// What it keeps on disk is its own key and the membership: no key for a secret, no transcript.
	_ = filepath.WalkDir(w.dir, func(p string, e os.DirEntry, err error) error {
		if err == nil && !e.IsDir() && !slices.Contains([]string{"device-key.json", "membership.json", "voter.crt", "voter.key"}, e.Name()) {
			t.Error("unexpected file", p)
		}
		return nil
	})
}

func TestTakesOnlyItsCoordinatorsPlan(t *testing.T) {
	d := newDesk(t, "desk-a", 1)
	w := joined(t, d)
	w.beat()
	var said struct {
		Node voterNode `json:"node"`
	}
	raw, _ := json.Marshal(d.said["store"])
	_ = json.Unmarshal(raw, &said)
	cert := func(n int) string {
		return fmt.Sprintf("-----BEGIN CERTIFICATE-----\n%d\n-----END CERTIFICATE-----\n", n)
	}
	a, b := voterNode{"desk-a", "192.0.2.1:7788", cert(1)}, voterNode{"desk-b", "192.0.2.2:7788", cert(2)}
	good := d.plan(2, a, b, said.Node)
	other := *newDesk(t, "desk-a", 7).plan(2, a, b, said.Node)
	swapped := *good
	swapped.Nodes = []voterNode{a, {"desk-b", "192.0.2.66:7788", cert(2)}, said.Node}
	for name, p := range map[string]*voterPlan{"another signer": &other, "changed address": &swapped, "two voters": d.plan(2, a, said.Node), "without this one": d.plan(2, a, b, voterNode{"pi", said.Node.Address, cert(3)}),
		"an option as address": d.plan(2, a, voterNode{"desk-b", "-x:1", cert(2)}, said.Node)} {
		w.refused, d.reply = "", map[string]any{"store": map[string]any{"plan": p}}
		w.beat()
		if w.membership().Plan != nil || w.refused == "" {
			t.Errorf("%s: taken", name)
		}
	}
	d.reply = map[string]any{"store": map[string]any{"plan": good}}
	w.beat()
	if m := w.membership(); m.Plan == nil || m.Plan.Generation != 2 {
		t.Fatal("the coordinator's own plan was refused: ", w.refused)
	}
	d.reply = map[string]any{"store": map[string]any{"plan": d.plan(1, a, b, said.Node)}}
	w.beat()
	if w.membership().Plan.Generation != 2 {
		t.Error("an older plan was taken")
	}
	d.reply = map[string]any{"store": map[string]any{"off": true}}
	w.beat()
	if _, err := os.Stat(filepath.Join(w.store.dir, "voter.key")); w.membership().Plan != nil || err == nil {
		t.Error("the store wasn't erased")
	}
}

func TestFollowsTheNextCoordinatorAndErasesWhenRemoved(t *testing.T) {
	a, b := newDesk(t, "desk-a", 1), newDesk(t, "desk-b", 2)
	w := joined(t, a)
	a.reply = map[string]any{"successors": []candidate{{"desk-b", publicText(b.key), "desk-b", b.URL}}}
	w.beat()
	g := roleGrant{DeviceID: "desk-b", PublicKey: publicText(b.key), Roles: []string{"coordinator"}, Epoch: 1, SignerID: "desk-a"}
	text, err := grantText(g, "cluster-1")
	g.Signature = signed(a.key, text, err)
	allowed := false
	b.claim = func(nonce string) *leaderClaim {
		c := &leaderClaim{ClusterID: "cluster-1", Epoch: 2, Holder: "desk-b", PublicKey: publicText(b.key), Name: "desk-b", Nonce: nonce}
		if allowed {
			c.Chain = append(c.Chain, struct {
				Epoch    int       `json:"epoch"`
				Grant    roleGrant `json:"grant"`
				Approver *approver `json:"approver"`
			}{2, g, nil})
		}
		text, err := leaderText(*c)
		c.Signature = signed(b.key, text, err)
		return c
	}
	a.gone = true
	for range 4 {
		w.beat()
	}
	if w.membership().Leader != "desk-a" {
		t.Fatal("followed a device no owner let coordinate")
	}
	allowed = true
	if out := w.beat(); out != "ok" || w.membership().Leader != "desk-b" {
		t.Fatal(out, w.membership().Leader)
	}
	b.reply = map[string]any{"status": 401, "code": "revoked"}
	if out := w.beat(); out != "removed" || w.membership() != nil {
		t.Fatal(out)
	}
	if _, err := os.Stat(w.file("device-key.json")); err == nil {
		t.Error("its key is still there")
	}
}

// Three real stores: they find each other with this program's certificates and nobody else's, and one can be lost.
func TestThreeStores(t *testing.T) {
	binary := os.Getenv("CANTRIP_STORE_BINARY")
	if binary == "" {
		t.Skip("CANTRIP_STORE_BINARY names no store")
	}
	var nodes []voterNode
	var stores []*sidecar
	for i := range 3 {
		s := &sidecar{dir: t.TempDir(), binary: binary, log: t.Logf}
		cert, err := s.certificate()
		if err != nil {
			t.Fatal(err)
		}
		port, _ := freePort()
		nodes = append(nodes, voterNode{fmt.Sprintf("n%d", i), fmt.Sprintf("127.0.0.1:%d", port), cert})
		stores = append(stores, s)
		t.Cleanup(s.halt)
	}
	p := voterPlan{Generation: 1, Nodes: nodes, Password: "secret"}
	for i, s := range stores {
		if err := s.run(p, nodes[i].ID); err != nil {
			t.Fatal(err)
		}
	}
	ready := func(s *sidecar) bool {
		for end := time.Now().Add(30 * time.Second); time.Now().Before(end); time.Sleep(200 * time.Millisecond) {
			if _, ok := s.state(); ok {
				return true
			}
		}
		return false
	}
	for i, s := range stores {
		if !ready(s) {
			t.Fatal("not ready: ", i)
		}
	}
	execute := func(s *sidecar, password string) int {
		r, _ := http.NewRequest("POST", fmt.Sprintf("http://127.0.0.1:%d/db/execute?transaction", s.port), strings.NewReader(`["CREATE TABLE IF NOT EXISTS x (a INTEGER)"]`))
		r.SetBasicAuth("cantrip", password)
		r.Header.Set("content-type", "application/json")
		res, err := (&http.Client{Timeout: 5 * time.Second}).Do(r)
		if err != nil {
			return 0
		}
		res.Body.Close()
		return res.StatusCode
	}
	if a, b := execute(stores[1], "secret"), execute(stores[1], "wrong"); a != 200 || b != 401 {
		t.Fatal("with the password ", a, ", without ", b)
	}
	// Whichever leads hands it over, and only that one can.
	for _, to := range []string{"n1", "n2", "n0"} {
		moved := 0
		for _, s := range stores {
			if done, err := s.handOver(to); err != nil {
				t.Error("handing over to ", to, ": ", err)
			} else if done {
				moved++
			}
		}
		if moved > 1 {
			t.Error("handed over ", moved, " times to ", to)
		}
		status := 0
		for end := time.Now().Add(time.Second); status != 200 && time.Now().Before(end); time.Sleep(20 * time.Millisecond) {
			status = execute(stores[1], "secret")
		}
		if status != 200 {
			t.Error("nothing can be written after handing over to ", to, ": ", status)
		}
		if done, _ := stores[1].handOver(to); done {
			t.Error(to, " didn't get it")
		}
	}
	// A store with a certificate the others don't have never gets in.
	stranger := &sidecar{dir: t.TempDir(), binary: binary, log: func(string, ...any) {}}
	cert, _ := stranger.certificate()
	port, _ := freePort()
	me := voterNode{"n9", fmt.Sprintf("127.0.0.1:%d", port), cert}
	if err := stranger.run(voterPlan{Generation: 2, Nodes: append(slices.Clone(nodes), me), Password: "secret"}, "n9"); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(stranger.halt)
	stores[0].halt()
	time.Sleep(4 * time.Second)
	if _, ok := stranger.state(); ok {
		t.Error("a store nobody trusts got in")
	}
	if !ready(stores[1]) || execute(stores[2], "secret") != 200 {
		t.Error("two of three don't go on")
	}
	if err := stores[0].run(p, "n0"); err != nil || !ready(stores[0]) {
		t.Error("the lost one didn't come back: ", err)
	}
}

// A witness that was killed leaves its store running; the next one ends it, and never another program that got its number.
func TestEndsTheStoreAKilledWitnessLeft(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("needs sleep and nc")
	}
	start := func(name string, args ...string) (*exec.Cmd, chan error) {
		c, ended := exec.Command(name, args...), make(chan error, 1)
		if err := c.Start(); err != nil {
			t.Skip(err)
		}
		t.Cleanup(func() { _ = c.Process.Kill() })
		go func() { ended <- c.Wait() }()
		return c, ended
	}
	s := &sidecar{dir: t.TempDir(), log: t.Logf}
	port, _ := freePort()
	address := "127.0.0.1:" + strconv.Itoa(port)
	other, otherEnded := start("sleep", "30")
	_ = writePrivate(s.pidFile(), []byte(fmt.Sprintf("%d %s\n", other.Process.Pid, address)))
	s.endOrphan()
	select {
	case <-otherEnded:
		t.Fatal("ended a program that isn't a store")
	case <-time.After(300 * time.Millisecond):
	}
	left, leftEnded := start("nc", "-lk", "127.0.0.1", strconv.Itoa(port))
	for range 50 {
		if listens(address) {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	_ = writePrivate(s.pidFile(), []byte(fmt.Sprintf("%d %s\n", left.Process.Pid, address)))
	s.endOrphan()
	select {
	case <-leftEnded:
	case <-time.After(3 * time.Second):
		t.Fatal("the store is still there")
	}
}
