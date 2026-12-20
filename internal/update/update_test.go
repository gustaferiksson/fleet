package update_test

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/gustaferiksson/fleet/internal/update"
)

var published = time.Date(2026, 12, 20, 12, 0, 0, 0, time.UTC)

func sha(data string) string {
	sum := sha256.Sum256([]byte(data))
	return hex.EncodeToString(sum[:])
}

func manifest(version, url, binary string) update.Manifest {
	return update.Manifest{Version: version, Published: published, Binaries: []update.Binary{
		{OS: runtime.GOOS, Arch: runtime.GOARCH, SHA256: sha(binary), URL: url},
	}}
}

func signed(t *testing.T, m update.Manifest, key ed25519.PrivateKey) ([]byte, []byte) {
	data, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	return data, ed25519.Sign(key, data)
}

func TestPublicKey(t *testing.T) {
	if len(update.PublicKey) != ed25519.PublicKeySize {
		t.Fatalf("compiled-in key has %d bytes", len(update.PublicKey))
	}
}

func TestVerify(t *testing.T) {
	public, private, _ := ed25519.GenerateKey(rand.Reader)
	_, otherPrivate, _ := ed25519.GenerateKey(rand.Reader)
	data, sig := signed(t, manifest("0.2.0", "https://example.com/fleet", "new"), private)

	m, err := update.Verify(data, sig, public)
	if err != nil || m.Version != "0.2.0" || len(m.Binaries) != 1 || !m.Published.Equal(published) {
		t.Fatalf("valid manifest: %+v %v", m, err)
	}

	tampered := []byte(strings.Replace(string(data), "0.2.0", "0.2.1", 1))
	_, otherSig := signed(t, manifest("0.2.0", "https://example.com/fleet", "new"), otherPrivate)
	httpData, httpSig := signed(t, manifest("0.2.0", "http://example.com/fleet", "new"), private)
	badVersion, badVersionSig := signed(t, manifest("0.2", "https://example.com/fleet", "new"), private)
	badHash := manifest("0.2.0", "https://example.com/fleet", "new")
	badHash.Binaries[0].SHA256 = "abc"
	badHashData, badHashSig := signed(t, badHash, private)

	tests := []struct {
		name string
		data []byte
		sig  []byte
	}{
		{"tampered manifest", tampered, sig},
		{"signed by another key", data, otherSig},
		{"truncated signature", data, sig[:63]},
		{"empty signature", data, nil},
		{"plain http url", httpData, httpSig},
		{"malformed version", badVersion, badVersionSig},
		{"malformed sha256", badHashData, badHashSig},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if _, err := update.Verify(tt.data, tt.sig, public); err == nil {
				t.Fatal("accepted")
			}
		})
	}
}

func TestDecide(t *testing.T) {
	m := update.Manifest{Version: "0.2.0", Published: published, Binaries: []update.Binary{
		{OS: "linux", Arch: "amd64", SHA256: sha("linux"), URL: "https://example.com/fleet-linux-amd64"},
		{OS: "darwin", Arch: "arm64", SHA256: sha("darwin"), URL: "https://example.com/fleet-darwin-arm64"},
	}}
	policy := func(age time.Duration, change func(*update.Policy)) update.Policy {
		p := update.Policy{Current: "0.1.9", OS: "darwin", Arch: "arm64", Now: published.Add(age)}
		change(&p)
		return p
	}
	none := func(*update.Policy) {}

	tests := []struct {
		name   string
		policy update.Policy
		want   string
	}{
		{"newer and a day old", policy(25*time.Hour, none), "darwin"},
		{"picks the host's arch", policy(25*time.Hour, func(p *update.Policy) { p.OS = "linux"; p.Arch = "amd64" }), "linux"},
		{"minor beats patch", policy(25*time.Hour, func(p *update.Policy) { p.Current = "0.1.10" }), "darwin"},
		{"same version", policy(25*time.Hour, func(p *update.Policy) { p.Current = "0.2.0" }), "skip"},
		{"older release", policy(25*time.Hour, func(p *update.Policy) { p.Current = "0.10.0" }), "skip"},
		{"too new", policy(23*time.Hour, none), "skip"},
		{"too new, --now", policy(time.Hour, func(p *update.Policy) { p.Immediately = true }), "darwin"},
		{"watcher waits 48 h", policy(47*time.Hour, func(p *update.Policy) { p.Watcher = true }), "skip"},
		{"watcher after 48 h", policy(49*time.Hour, func(p *update.Policy) { p.Watcher = true }), "darwin"},
		{"rolled back before", policy(72*time.Hour, func(p *update.Policy) { p.Failed = "0.2.0" }), "skip"},
		{"rolled back before, --now", policy(72*time.Hour, func(p *update.Policy) { p.Failed = "0.2.0"; p.Immediately = true }), "darwin"},
		{"an older version failed", policy(25*time.Hour, func(p *update.Policy) { p.Failed = "0.1.9" }), "darwin"},
		{"no binary for the arch", policy(25*time.Hour, func(p *update.Policy) { p.Arch = "amd64" }), "error"},
		{"dev build", policy(25*time.Hour, func(p *update.Policy) { p.Current = "dev" }), "error"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			bin, err := update.Decide(m, tt.policy)
			got := strings.TrimPrefix(bin.URL, "https://example.com/fleet-")
			if errors.Is(err, update.ErrSkip) {
				got = "skip"
			} else if err != nil {
				got = "error"
			}
			if !strings.HasPrefix(got, tt.want) {
				t.Fatalf("got %s (%v), want %s", got, err, tt.want)
			}
		})
	}
}

type release struct {
	t        *testing.T
	server   *httptest.Server
	key      ed25519.PublicKey
	binary   string
	state    string
	restarts int
	healthy  func(version string) error
}

func newRelease(t *testing.T, served string) *release {
	public, private, _ := ed25519.GenerateKey(rand.Reader)
	r := &release{t: t, key: public, binary: filepath.Join(t.TempDir(), "fleet"), state: t.TempDir(), healthy: func(string) error { return nil }}
	if err := os.WriteFile(r.binary, []byte("old"), 0o755); err != nil {
		t.Fatal(err)
	}

	mux := http.NewServeMux()
	r.server = httptest.NewTLSServer(mux)
	t.Cleanup(r.server.Close)

	data, sig := signed(t, manifest("0.2.0", r.server.URL+"/fleet-bin", "new"), private)
	mux.HandleFunc("GET /latest/manifest.json", func(w http.ResponseWriter, _ *http.Request) { w.Write(data) })
	mux.HandleFunc("GET /latest/manifest.sig", func(w http.ResponseWriter, _ *http.Request) { w.Write(sig) })
	mux.HandleFunc("GET /fleet-bin", func(w http.ResponseWriter, _ *http.Request) { io.WriteString(w, served) })
	return r
}

func (r *release) run(change func(*update.Options)) error {
	opts := update.Options{
		Binary:        r.binary,
		StateDir:      r.state,
		Version:       "0.1.0",
		BaseURL:       r.server.URL + "/latest/",
		Key:           r.key,
		Client:        r.server.Client(),
		Now:           func() time.Time { return published.Add(25 * time.Hour) },
		Restart:       func(context.Context) error { r.restarts++; return nil },
		Healthy:       func(_ context.Context, version string) error { return r.healthy(version) },
		HealthTimeout: 200 * time.Millisecond,
		Log:           io.Discard,
	}
	change(&opts)
	return update.Run(context.Background(), opts)
}

func (r *release) contents(path string) string {
	data, err := os.ReadFile(path)
	if err != nil {
		return "missing"
	}
	return string(data)
}

func TestRunUpdates(t *testing.T) {
	r := newRelease(t, "new")
	os.WriteFile(filepath.Join(r.state, "update.json"), []byte(`{"failedUpdate":"0.1.5"}`), 0o644)

	var checked string
	r.healthy = func(version string) error { checked = version; return nil }
	if err := r.run(func(*update.Options) {}); err != nil {
		t.Fatal(err)
	}

	if r.contents(r.binary) != "new" || r.contents(r.binary+".prev") != "old" || r.contents(r.binary+".new") != "missing" {
		t.Fatalf("binary %q, prev %q", r.contents(r.binary), r.contents(r.binary+".prev"))
	}
	if info, _ := os.Stat(r.binary); info.Mode().Perm() != 0o755 {
		t.Errorf("binary mode %v", info.Mode())
	}
	if r.restarts != 1 || checked != "0.2.0" {
		t.Errorf("restarts %d, health checked %q", r.restarts, checked)
	}
	if failed := update.FailedVersion(r.state); failed != "" {
		t.Errorf("failed version %q after a good update", failed)
	}
}

func TestRunRollsBack(t *testing.T) {
	r := newRelease(t, "new")
	r.healthy = func(string) error { return errors.New("agent not answering") }

	if err := r.run(func(*update.Options) {}); err == nil {
		t.Fatal("unhealthy update reported success")
	}
	if r.contents(r.binary) != "old" {
		t.Fatalf("binary %q after rollback", r.contents(r.binary))
	}
	if r.restarts != 2 {
		t.Errorf("restarts %d, want the update's and the rollback's", r.restarts)
	}
	if failed := update.FailedVersion(r.state); failed != "0.2.0" {
		t.Fatalf("failed version %q", failed)
	}

	if err := r.run(func(*update.Options) {}); !errors.Is(err, update.ErrSkip) {
		t.Fatalf("retried a rolled-back version: %v", err)
	}

	r.healthy = func(string) error { return nil }
	if err := r.run(func(o *update.Options) { o.Immediately = true }); err != nil {
		t.Fatal(err)
	}
	if r.contents(r.binary) != "new" || update.FailedVersion(r.state) != "" {
		t.Fatalf("--now retry: binary %q, failed %q", r.contents(r.binary), update.FailedVersion(r.state))
	}
}

func TestRollbackRecordDoesNotFollowSymlinks(t *testing.T) {
	r := newRelease(t, "new")
	r.healthy = func(string) error { return errors.New("agent not answering") }
	victim := filepath.Join(t.TempDir(), "shadow")
	os.WriteFile(victim, []byte("root:x:0:0"), 0o644)
	os.Symlink(victim, filepath.Join(r.state, "update.json.tmp"))

	if err := r.run(func(*update.Options) {}); err == nil {
		t.Fatal("unhealthy update reported success")
	}
	if r.contents(victim) != "root:x:0:0" {
		t.Fatalf("wrote through the symlink: %q", r.contents(victim))
	}
	if failed := update.FailedVersion(r.state); failed != "0.2.0" {
		t.Fatalf("failed version %q", failed)
	}
	if info, err := os.Lstat(filepath.Join(r.state, "update.json")); err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0o644 {
		t.Fatalf("update.json %v %v", info, err)
	}
}

func TestRunRollsBackWhenRestartFails(t *testing.T) {
	r := newRelease(t, "new")
	err := r.run(func(o *update.Options) {
		o.Restart = func(context.Context) error {
			r.restarts++
			if r.restarts == 1 {
				return errors.New("systemctl failed")
			}
			return nil
		}
	})
	if err == nil || r.contents(r.binary) != "old" || r.restarts != 2 || update.FailedVersion(r.state) != "0.2.0" {
		t.Fatalf("err %v, binary %q, restarts %d", err, r.contents(r.binary), r.restarts)
	}
}

func TestRunRejectsWrongHash(t *testing.T) {
	r := newRelease(t, "tampered")
	if err := r.run(func(*update.Options) {}); err == nil || !strings.Contains(err.Error(), "sha256") {
		t.Fatalf("err %v", err)
	}
	if r.contents(r.binary) != "old" || r.contents(r.binary+".new") != "missing" || r.contents(r.binary+".prev") != "missing" || r.restarts != 0 {
		t.Fatalf("binary %q, restarts %d", r.contents(r.binary), r.restarts)
	}
}

func TestRunRejectsForeignSignature(t *testing.T) {
	r := newRelease(t, "new")
	other, _, _ := ed25519.GenerateKey(rand.Reader)
	if err := r.run(func(o *update.Options) { o.Key = other }); err == nil {
		t.Fatal("accepted a manifest signed by another key")
	}
	if r.contents(r.binary) != "old" || r.restarts != 0 {
		t.Fatal("touched the binary")
	}
}

func TestRunCheckOnly(t *testing.T) {
	r := newRelease(t, "new")
	var out strings.Builder
	if err := r.run(func(o *update.Options) { o.CheckOnly = true; o.Log = &out }); err != nil {
		t.Fatal(err)
	}
	if r.contents(r.binary) != "old" || r.restarts != 0 || !strings.Contains(out.String(), "0.2.0") {
		t.Fatalf("binary %q, output %q", r.contents(r.binary), out.String())
	}
}
