package sign_test

import (
	"encoding/json"
	"flag"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/gustaferiksson/fleet/internal/fleettest"
	"github.com/gustaferiksson/fleet/internal/keys"
	"github.com/gustaferiksson/fleet/internal/sign"
)

var update = flag.Bool("update", false, "rewrite the go-* fixtures in protocol/fixtures")

const target = "target-spki-id"

var start = time.Unix(1_800_000_000, 0)

func newVerifier(clock *time.Time) *sign.Verifier {
	return sign.NewVerifier(target, func() time.Time { return *clock })
}

func signedRequest(by fleettest.Signer, method, path, body string, at time.Time) *http.Request {
	r := httptest.NewRequest(method, path, strings.NewReader(body))
	by.SignRequest(r, target, at)
	return r
}

func TestVerify(t *testing.T) {
	read := fleettest.NewSigner(keys.Read, "iPhone")
	action := fleettest.NewSigner(keys.Action, "iPhone")
	outsider := fleettest.NewSigner(keys.Action, "outsider")
	set := action.SignSet(1, read, action)

	tests := []struct {
		name    string
		request func() *http.Request
		roles   []keys.Role
		ok      bool
	}{
		{"valid read", func() *http.Request { return signedRequest(read, "GET", "/status", "", start.Add(time.Second)) }, []keys.Role{keys.Read}, true},
		{"valid with body", func() *http.Request {
			return signedRequest(action, "POST", "/restart", `{"service":"a"}`, start.Add(time.Second))
		}, []keys.Role{keys.Action}, true},
		{"unknown key", func() *http.Request { return signedRequest(outsider, "GET", "/status", "", start) }, []keys.Role{keys.Action}, false},
		{"skew past", func() *http.Request { return signedRequest(read, "GET", "/status", "", start.Add(-61*time.Second)) }, []keys.Role{keys.Read}, false},
		{"skew future", func() *http.Request { return signedRequest(read, "GET", "/status", "", start.Add(61*time.Second)) }, []keys.Role{keys.Read}, false},
		{"before server start", func() *http.Request { return signedRequest(read, "GET", "/status", "", start.Add(-time.Second)) }, []keys.Role{keys.Read}, false},
		{"other target", func() *http.Request {
			r := httptest.NewRequest("GET", "/status", nil)
			read.SignRequest(r, "other-host", start)
			return r
		}, []keys.Role{keys.Read}, false},
		{"body changed", func() *http.Request {
			r := signedRequest(action, "POST", "/restart", `{"service":"a"}`, start)
			signed := r.Header.Clone()
			r = httptest.NewRequest("POST", "/restart", strings.NewReader(`{"service":"b"}`))
			r.Header = signed
			return r
		}, []keys.Role{keys.Action}, false},
		{"query changed", func() *http.Request {
			r := signedRequest(read, "GET", "/logs?service=a", "", start)
			signed := r.Header.Clone()
			r = httptest.NewRequest("GET", "/logs?service=b", nil)
			r.Header = signed
			return r
		}, []keys.Role{keys.Read}, false},
		{"method changed", func() *http.Request {
			r := signedRequest(action, "POST", "/reboot", "", start)
			r.Method = "GET"
			return r
		}, []keys.Role{keys.Action}, false},
		{"key swapped for another enrolled key", func() *http.Request {
			r := signedRequest(read, "GET", "/status", "", start)
			r.Header.Set("Fleet-Key", action.Key.ID)
			return r
		}, []keys.Role{keys.Action, keys.Read}, false},
		{"short nonce", func() *http.Request {
			r := signedRequest(read, "GET", "/status", "", start)
			r.Header.Set("Fleet-Nonce", "AAAA")
			return r
		}, []keys.Role{keys.Read}, false},
		{"missing signature", func() *http.Request {
			r := signedRequest(read, "GET", "/status", "", start)
			r.Header.Del("Fleet-Signature")
			return r
		}, []keys.Role{keys.Read}, false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			now := start
			_, err := newVerifier(&now).Verify(httptest.NewRecorder(), tt.request(), func() keys.Set { return set }, tt.roles...)
			if tt.ok && err != nil {
				t.Fatalf("rejected: %v", err)
			}
			if !tt.ok && err == nil {
				t.Fatal("accepted")
			}
		})
	}
}

func TestVerifyWrongRole(t *testing.T) {
	read := fleettest.NewSigner(keys.Read, "iPhone")
	action := fleettest.NewSigner(keys.Action, "iPhone")
	now := start

	set := action.SignSet(1, read, action)

	_, err := newVerifier(&now).Verify(httptest.NewRecorder(), signedRequest(read, "POST", "/reboot", "", start), func() keys.Set { return set }, keys.Action)
	if err != sign.ErrRole {
		t.Fatalf("got %v, want ErrRole", err)
	}
}

func TestVerifyRejectsReplay(t *testing.T) {
	read := fleettest.NewSigner(keys.Read, "iPhone")
	action := fleettest.NewSigner(keys.Action, "iPhone")
	set := action.SignSet(1, read, action)
	now := start
	verifier := newVerifier(&now)

	first := signedRequest(read, "GET", "/status", "", start)
	replay := httptest.NewRequest("GET", "/status", nil)
	replay.Header = first.Header.Clone()

	if _, err := verifier.Verify(httptest.NewRecorder(), first, func() keys.Set { return set }, keys.Read); err != nil {
		t.Fatalf("first request rejected: %v", err)
	}
	now = start.Add(59 * time.Second)
	if _, err := verifier.Verify(httptest.NewRecorder(), replay, func() keys.Set { return set }, keys.Read); err == nil {
		t.Fatal("replay accepted")
	}
}

func TestVerifyRejectsAKeyRevokedWhileTheBodyArrives(t *testing.T) {
	action := fleettest.NewSigner(keys.Action, "iPhone")
	set := action.SignSet(1, action)
	now := start

	request := signedRequest(action, "POST", "/reboot", "{}", start)
	request.Body = io.NopCloser(io.MultiReader(strings.NewReader("{"), readerFunc(func(p []byte) (int, error) {
		set = keys.Set{}
		return copy(p, "}"), io.EOF
	})))
	if _, err := newVerifier(&now).Verify(httptest.NewRecorder(), request, func() keys.Set { return set }, keys.Action); err == nil {
		t.Fatal("accepted a revoked key")
	}
}

type readerFunc func(p []byte) (int, error)

func (f readerFunc) Read(p []byte) (int, error) { return f(p) }

func TestVerifyFixtures(t *testing.T) {
	dir := filepath.Join("..", "..", "protocol", "fixtures")
	if *update {
		writeFixtures(t, dir)
	}

	keysets, _ := filepath.Glob(filepath.Join(dir, "*-keyset.json"))
	requests, _ := filepath.Glob(filepath.Join(dir, "*-signed-request.json"))
	if len(keysets) == 0 || len(requests) == 0 {
		t.Fatalf("missing fixtures in %s", dir)
	}

	for _, path := range keysets {
		t.Run(filepath.Base(path), func(t *testing.T) {
			var set keys.Set
			readFixture(t, path, &set)
			if err := keys.AcceptEnrollment(set); err != nil {
				t.Fatal(err)
			}
		})
	}

	for _, path := range requests {
		t.Run(filepath.Base(path), func(t *testing.T) {
			var f requestFixture
			readFixture(t, path, &f)
			set := keys.Set{Version: 1, Keys: []keys.Key{{ID: f.KeyID, SPKI: f.PublicKey, Role: keys.Read}}}

			for _, req := range f.Requests {
				message := sign.Message(req.Target, req.Method, req.Path, req.Headers["Fleet-Time"], req.Headers["Fleet-Nonce"], []byte(req.Body))
				if string(message) != req.SignedString {
					t.Fatalf("%s %s: signed string differs:\n%q\n%q", req.Method, req.Path, message, req.SignedString)
				}

				seconds, err := strconv.ParseInt(req.Headers["Fleet-Time"], 10, 64)
				if err != nil {
					t.Fatal(err)
				}

				now := time.Unix(seconds, 0)
				r := httptest.NewRequest(req.Method, req.Path, strings.NewReader(req.Body))
				for name, value := range req.Headers {
					r.Header.Set(name, value)
				}
				verifier := sign.NewVerifier(req.Target, func() time.Time { return now })
				if _, err := verifier.Verify(httptest.NewRecorder(), r, func() keys.Set { return set }, keys.Read); err != nil {
					t.Fatalf("%s %s: %v", req.Method, req.Path, err)
				}
			}
		})
	}
}

type requestFixture struct {
	KeyID     string          `json:"keyId"`
	PublicKey string          `json:"publicKey"`
	Requests  []signedFixture `json:"requests"`
}

type signedFixture struct {
	Target       string            `json:"target"`
	Method       string            `json:"method"`
	Path         string            `json:"path"`
	Body         string            `json:"body"`
	Headers      map[string]string `json:"headers"`
	SignedString string            `json:"signedString"`
}

func readFixture(t *testing.T, path string, v any) {
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, v); err != nil {
		t.Fatal(err)
	}
}

func writeFixtures(t *testing.T, dir string) {
	read := fleettest.NewSigner(keys.Read, "iPhone")
	action := fleettest.NewSigner(keys.Action, "iPhone")
	target := fleettest.NewSigner(keys.Status, "host").Key.ID
	at := time.Now()

	f := requestFixture{KeyID: action.Key.ID, PublicKey: action.Key.SPKI}
	for _, req := range []struct{ method, path, body string }{
		{"GET", "/logs?service=caddy.service&lines=200&follow=true", ""},
		{"POST", "/restart", `{"service":"caddy.service"}`},
	} {
		r := httptest.NewRequest(req.method, req.path, strings.NewReader(req.body))
		action.SignRequest(r, target, at)
		headers := map[string]string{}
		for _, name := range []string{"Fleet-Key", "Fleet-Time", "Fleet-Nonce", "Fleet-Signature"} {
			headers[name] = r.Header.Get(name)
		}
		message := sign.Message(target, req.method, req.path, headers["Fleet-Time"], headers["Fleet-Nonce"], []byte(req.body))
		f.Requests = append(f.Requests, signedFixture{target, req.method, req.path, req.body, headers, string(message)})
	}

	writeJSON(t, filepath.Join(dir, "go-signed-request.json"), f)
	writeJSON(t, filepath.Join(dir, "go-keyset.json"), action.SignSet(1, read, action))
}

func writeJSON(t *testing.T, path string, v any) {
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, append(data, '\n'), 0o644); err != nil {
		t.Fatal(err)
	}
}
