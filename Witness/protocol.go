package main

import (
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/sha256"
	"encoding/base64"
	"fmt"
	"math/big"
	"regexp"
	"slices"
	"strconv"
	"strings"
)

// The part of the cluster's protocol a witness speaks. It mirrors Sources/CantripCluster (ClusterProtocol,
// ClusterStandby and ClusterVoters); Tests/Fixtures/cluster holds all three implementations to the same text.

const (
	protocolVersion = 1
	witnessTier     = "witness"
	voterRole       = "voter"
	coordinatorRole = "coordinator"
	clientPrefix    = "client:"
)

type field struct{ key, value string }

// canonical is the text a signature covers: one line per field. A value with a line break can't be signed.
func canonical(domain string, fields ...field) (string, error) {
	lines := []string{"cantrip-cluster/" + domain + "/v1"}
	for _, f := range fields {
		if strings.ContainsAny(f.value, "\r\n") {
			return "", fmt.Errorf("field %s cannot be signed: contains a line break", f.key)
		}
		lines = append(lines, f.key+"="+f.value)
	}
	return strings.Join(lines, "\n"), nil
}

func sortedList(values []string) string {
	v := slices.Clone(values)
	slices.Sort(v)
	return strings.Join(v, ",")
}

// verify checks an Ed25519 device key, or a paired client's P-256 key (65 bytes, raw r||s over SHA-256).
func verify(text, signature, publicKey string) bool {
	sig, err1 := base64.StdEncoding.DecodeString(signature)
	key, err2 := base64.StdEncoding.DecodeString(publicKey)
	if err1 != nil || err2 != nil || len(sig) != 64 {
		return false
	}
	switch len(key) {
	case ed25519.PublicKeySize:
		return ed25519.Verify(key, []byte(text), sig)
	case 65:
		p, err := ecdsa.ParseUncompressedPublicKey(elliptic.P256(), key)
		if err != nil {
			return false
		}
		sum := sha256.Sum256([]byte(text))
		return ecdsa.Verify(p, sum[:], new(big.Int).SetBytes(sig[:32]), new(big.Int).SetBytes(sig[32:]))
	}
	return false
}

type roleGrant struct {
	DeviceID  string   `json:"deviceId"`
	PublicKey string   `json:"publicKey"`
	Roles     []string `json:"roles"`
	Epoch     int      `json:"epoch"`
	SignerID  string   `json:"signerId"`
	Signature string   `json:"signature"`
}

type approver struct {
	ID        string `json:"id"`
	Name      string `json:"name"`
	PublicKey string `json:"publicKey"`
	Nonce     string `json:"nonce"`
	SignerID  string `json:"signerId"`
	Signature string `json:"signature"`
}

type position struct {
	Log string `json:"log"`
	Seq int64  `json:"seq"`
}

type leaderClaim struct {
	ClusterID string    `json:"clusterId"`
	Epoch     int       `json:"epoch"`
	Holder    string    `json:"holder"`
	PublicKey string    `json:"publicKey"`
	Name      string    `json:"name"`
	Since     *position `json:"since"`
	Chain     []struct {
		Epoch    int       `json:"epoch"`
		Grant    roleGrant `json:"grant"`
		Approver *approver `json:"approver"`
	} `json:"chain"`
	Nonce     string `json:"nonce"`
	Signature string `json:"signature"`
}

type rank struct {
	epoch  int
	holder string
}

func (a rank) less(b rank) bool {
	return a.epoch < b.epoch || a.epoch == b.epoch && a.holder < b.holder
}

func grantText(g roleGrant, cluster string) (string, error) {
	return canonical("role-grant", field{"cluster", cluster}, field{"device", g.DeviceID}, field{"key", g.PublicKey}, field{"roles", sortedList(g.Roles)},
		field{"epoch", strconv.Itoa(g.Epoch)}, field{"signer", g.SignerID})
}

func leaderText(c leaderClaim) (string, error) {
	p := position{}
	if c.Since != nil {
		p = *c.Since
	}
	return canonical("leader", field{"cluster", c.ClusterID}, field{"epoch", strconv.Itoa(c.Epoch)}, field{"holder", c.Holder}, field{"key", c.PublicKey}, field{"name", c.Name},
		field{"log", p.Log}, field{"seq", strconv.FormatInt(p.Seq, 10)}, field{"nonce", c.Nonce})
}

// signedBy says whether text could be made and carries the key's signature.
func signedBy(key, signature string, text string, err error) bool {
	return err == nil && key != "" && verify(text, signature, key)
}

// refusal says why a claim to coordinate doesn't count; "" when it does. Trusted holds the keys of the
// coordinators this device followed, by ID.
func (c leaderClaim) refusal(cluster, nonce string, now rank, trusted map[string]string, revoked []string) string {
	if c.ClusterID != cluster {
		return "it belongs to another cluster"
	}
	text, err := leaderText(c)
	if c.Nonce != nonce || !signedBy(c.PublicKey, c.Signature, text, err) {
		return "its signature does not verify"
	}
	gone := func(key string) bool { return slices.Contains(revoked, key) }
	if gone(c.PublicKey) {
		return "it was removed from the cluster"
	}
	keys := map[string]string{}
	for id, key := range trusted {
		if !gone(key) {
			keys[id] = key
		}
	}
	for _, step := range c.Chain[:min(len(c.Chain), 256)] {
		g := step.Grant
		if !slices.Contains(g.Roles, coordinatorRole) || gone(g.PublicKey) {
			continue
		}
		signer := keys[g.SignerID]
		if a := step.Approver; strings.HasPrefix(g.SignerID, clientPrefix) && a != nil && a.ID == g.SignerID && !gone(a.PublicKey) {
			text, err := canonical("approver", field{"id", a.ID}, field{"name", a.Name}, field{"key", a.PublicKey}, field{"nonce", a.Nonce}, field{"signer", a.SignerID})
			if signedBy(keys[a.SignerID], a.Signature, text, err) {
				signer = a.PublicKey
			}
		}
		if text, err := grantText(g, cluster); signedBy(signer, g.Signature, text, err) {
			keys[g.DeviceID] = g.PublicKey
		}
	}
	if keys[c.Holder] != c.PublicKey {
		return "no owner let it coordinate"
	}
	if !now.less(rank{c.Epoch, c.Holder}) {
		return "a newer coordinator is known"
	}
	return ""
}

type voterNode struct {
	ID      string `json:"id"`
	Address string `json:"address"`
	Cert    string `json:"cert"`
}

// `host:port`, and one certificate. It ends up in a command line and a file of trusted certificates.
var (
	nodeAddress = regexp.MustCompile(`^(\[[0-9a-fA-F:]+\]|[A-Za-z0-9.][A-Za-z0-9.-]*):[0-9]{1,5}$`)
	nodeCert    = regexp.MustCompile(`^-----BEGIN CERTIFICATE-----\n[A-Za-z0-9+/=\n]+\n-----END CERTIFICATE-----\n$`)
)

func (n voterNode) valid() bool {
	return nodeAddress.MatchString(n.Address) && len(n.Cert) < 4096 && nodeCert.MatchString(n.Cert)
}

type voterPlan struct {
	Generation int         `json:"generation"`
	Nodes      []voterNode `json:"nodes"`
	Password   string      `json:"password"`
	SignerID   string      `json:"signerId"`
	Signature  string      `json:"signature"`
}

func planText(p voterPlan, cluster string) (string, error) {
	var nodes []string
	for _, n := range p.Nodes {
		nodes = append(nodes, n.ID+"|"+n.Address+"|"+hashHex(n.Cert))
	}
	return canonical("voter-plan", field{"cluster", cluster}, field{"generation", strconv.Itoa(p.Generation)}, field{"nodes", sortedList(nodes)},
		field{"password", hashHex(p.Password)}, field{"signer", p.SignerID})
}

// refusal is why this device doesn't vote with this list, "" when it does. Both hosts ask the same.
func (p voterPlan) refusal(cluster, leader, leaderKey, device, cert string, current *voterPlan) string {
	text, err := planText(p, cluster)
	if p.SignerID != leader || !signedBy(leaderKey, p.Signature, text, err) {
		return "its signature does not verify"
	}
	if current != nil && p.Generation < current.Generation {
		return "it is older than the one in use"
	}
	if len(p.Nodes) < 3 || len(p.Nodes) > 6 {
		return "it doesn't name three to five voters"
	}
	mine := false
	for _, n := range p.Nodes {
		if !n.valid() {
			return "it names a voter with a malformed address"
		}
		mine = mine || n.ID == device && n.Cert == cert
	}
	if !mine {
		return "this device isn't on it"
	}
	return ""
}

func requestText(device, method, path string, ts int64, nonce, body string) (string, error) {
	return canonical("request", field{"device", device}, field{"method", method}, field{"path", path}, field{"ts", strconv.FormatInt(ts, 10)}, field{"nonce", nonce}, field{"body", hashHex(body)})
}
