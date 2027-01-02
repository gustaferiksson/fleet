package watch_test

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/gustaferiksson/fleet/internal/fleettest"
	"github.com/gustaferiksson/fleet/internal/keys"
	"github.com/gustaferiksson/fleet/internal/sign"
	"github.com/gustaferiksson/fleet/internal/watch"
)

const watchSPKI = "watch-spki-id"

type env struct {
	t         *testing.T
	state     string
	now       time.Time
	server    *watch.Server
	read      fleettest.Signer
	action    fleettest.Signer
	secondary fleettest.Signer
	statusKey keys.Key
}

func newEnv(t *testing.T) *env {
	e := &env{
		t:         t,
		state:     t.TempDir(),
		now:       time.Unix(1_800_000_000, 0),
		read:      fleettest.NewSigner(keys.Read, "iPhone"),
		action:    fleettest.NewSigner(keys.Action, "iPhone"),
		secondary: fleettest.NewSigner(keys.Status, "macmini watcher"),
	}
	e.restart()
	return e
}

func (e *env) restart() {
	server, err := watch.NewServer(watch.Options{Name: "atlas", Listen: "100.64.0.1:7444", StateDir: e.state, Now: func() time.Time { return e.now }}, watchSPKI, nil)
	if err != nil {
		e.t.Fatal(err)
	}
	e.server = server
}

func (e *env) enrolled() *env {
	rec := httptest.NewRecorder()
	e.server.ControlHandler().ServeHTTP(rec, httptest.NewRequest("POST", "/enroll", nil))

	var opened struct{ URL string }
	json.Unmarshal(rec.Body.Bytes(), &opened)
	u, _ := url.Parse(opened.URL)
	if u == nil || u.Query().Get("kind") != "watcher" || u.Query().Get("spki") != watchSPKI || u.Query().Get("addr") != "100.64.0.1:7444" {
		e.t.Fatalf("enrollment url %q", opened.URL)
	}

	body, _ := json.Marshal(map[string]any{"token": u.Query().Get("token"), "keyset": e.action.SignSet(1, e.read, e.action, e.secondary)})
	rec = httptest.NewRecorder()
	e.server.Handler().ServeHTTP(rec, httptest.NewRequest("POST", "/enroll", bytes.NewReader(body)))
	if rec.Code != http.StatusOK {
		e.t.Fatalf("enroll: %d %s", rec.Code, rec.Body)
	}

	var enrolled struct {
		Name string
		Key  keys.Key
	}
	json.Unmarshal(rec.Body.Bytes(), &enrolled)
	if enrolled.Name != "atlas" || enrolled.Key.Role != keys.Status {
		e.t.Fatalf("enroll answer %s", rec.Body)
	}
	if _, err := enrolled.Key.PublicKey(); err != nil {
		e.t.Fatal(err)
	}
	e.statusKey = enrolled.Key
	return e
}

func (e *env) do(by *fleettest.Signer, method, path, body string) *httptest.ResponseRecorder {
	r := httptest.NewRequest(method, path, strings.NewReader(body))
	if by != nil {
		by.SignRequest(r, watchSPKI, e.now)
	}
	rec := httptest.NewRecorder()
	e.server.Handler().ServeHTTP(rec, r)
	return rec
}

func (e *env) keyset(version int, members ...keys.Key) string {
	set := keys.Set{Version: version, Keys: members, SignedBy: e.action.Key.ID}
	set.Signature = e.action.Sign(set.Message())
	data, _ := json.Marshal(set)
	return string(data)
}

func TestAPIAuthorization(t *testing.T) {
	e := newEnv(t).enrolled()
	outsider := fleettest.NewSigner(keys.Action, "outsider")
	hosts := `[{"name":"juno","addr":"100.64.0.2:7443","spki":"` + strings.Repeat("A", 43) + `"}]`
	device := `{"token":"` + strings.Repeat("ab", 32) + `","environment":"sandbox"}`

	tests := []struct {
		name   string
		by     *fleettest.Signer
		method string
		path   string
		body   string
		code   int
	}{
		{"health by read", &e.read, "GET", "/health", "", http.StatusOK},
		{"health by secondary watcher", &e.secondary, "GET", "/health", "", http.StatusOK},
		{"health by action", &e.action, "GET", "/health", "", http.StatusForbidden},
		{"health by outsider", &outsider, "GET", "/health", "", http.StatusUnauthorized},
		{"health unsigned", nil, "GET", "/health", "", http.StatusUnauthorized},
		{"hosts by read", &e.read, "GET", "/hosts", "", http.StatusOK},
		{"hosts by watcher", &e.secondary, "GET", "/hosts", "", http.StatusForbidden},
		{"signed hosts by read", &e.read, "GET", "/hosts/signed", "", http.StatusOK},
		{"signed hosts by watcher", &e.secondary, "GET", "/hosts/signed", "", http.StatusOK},
		{"signed hosts by action", &e.action, "GET", "/hosts/signed", "", http.StatusForbidden},
		{"signed hosts by outsider", &outsider, "GET", "/hosts/signed", "", http.StatusUnauthorized},
		{"history by read", &e.read, "GET", "/history", "", http.StatusOK},
		{"history by watcher", &e.secondary, "GET", "/history", "", http.StatusForbidden},
		{"put hosts by read", &e.read, "PUT", "/hosts", hosts, http.StatusForbidden},
		{"put hosts by watcher", &e.secondary, "PUT", "/hosts", hosts, http.StatusForbidden},
		{"put hosts by action", &e.action, "PUT", "/hosts", hosts, http.StatusNoContent},
		{"put bad hosts", &e.action, "PUT", "/hosts", `[{"name":"a/b","addr":"x:1","spki":"x"}]`, http.StatusBadRequest},
		{"put watchers by read", &e.read, "PUT", "/watchers", hosts, http.StatusForbidden},
		{"put watchers by watcher", &e.secondary, "PUT", "/watchers", hosts, http.StatusForbidden},
		{"put watchers by action", &e.action, "PUT", "/watchers", hosts, http.StatusNoContent},
		{"put bad watchers", &e.action, "PUT", "/watchers", `[{"name":"juno","addr":"100.64.0.2","spki":""}]`, http.StatusBadRequest},
		{"signed watchers by read", &e.read, "GET", "/watchers/signed", "", http.StatusOK},
		{"signed watchers by watcher", &e.secondary, "GET", "/watchers/signed", "", http.StatusOK},
		{"signed watchers by outsider", &outsider, "GET", "/watchers/signed", "", http.StatusUnauthorized},
		{"signed watchers unsigned", nil, "GET", "/watchers/signed", "", http.StatusUnauthorized},
		{"keyset by read", &e.read, "GET", "/keyset", "", http.StatusOK},
		{"keyset by watcher", &e.secondary, "GET", "/keyset", "", http.StatusOK},
		{"put keyset by watcher", &e.secondary, "PUT", "/keyset", e.keyset(2, e.read.Key, e.action.Key), http.StatusForbidden},
		{"device by watcher", &e.secondary, "POST", "/devices", device, http.StatusForbidden},
		{"device by read", &e.read, "POST", "/devices", device, http.StatusNoContent},
		{"bad device environment", &e.read, "POST", "/devices", strings.Replace(device, "sandbox", "staging", 1), http.StatusBadRequest},
		{"put keyset by read", &e.read, "PUT", "/keyset", e.keyset(2, e.read.Key, e.action.Key), http.StatusNoContent},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if rec := e.do(tt.by, tt.method, tt.path, tt.body); rec.Code != tt.code {
				t.Fatalf("got %d, want %d: %s", rec.Code, tt.code, rec.Body)
			}
		})
	}
}

func TestWatcherEnrollmentClosed(t *testing.T) {
	e := newEnv(t)
	body, _ := json.Marshal(map[string]any{"token": "", "keyset": e.action.SignSet(1, e.read, e.action)})
	rec := httptest.NewRecorder()
	e.server.Handler().ServeHTTP(rec, httptest.NewRequest("POST", "/enroll", bytes.NewReader(body)))
	if rec.Code != http.StatusForbidden {
		t.Fatalf("enroll without window: %d", rec.Code)
	}
}

func TestKeysetAndHostsPersist(t *testing.T) {
	e := newEnv(t).enrolled()
	ipad := fleettest.NewSigner(keys.Read, "iPad")

	if rec := e.do(&e.action, "PUT", "/keyset", e.keyset(2, e.read.Key, e.action.Key, ipad.Key)); rec.Code != http.StatusNoContent {
		t.Fatalf("v2: %d %s", rec.Code, rec.Body)
	}
	if rec := e.do(&e.action, "PUT", "/keyset", e.keyset(2, e.read.Key, e.action.Key)); rec.Code != http.StatusConflict {
		t.Fatalf("same version again: %d", rec.Code)
	}

	hosts := `[{"name":"juno","addr":"100.64.0.2:7443","spki":"` + strings.Repeat("A", 43) + `"}]`
	if rec := e.do(&e.action, "PUT", "/hosts", hosts); rec.Code != http.StatusNoContent {
		t.Fatalf("hosts: %d %s", rec.Code, rec.Body)
	}

	e.restart()
	if rec := e.do(&e.secondary, "GET", "/health", ""); rec.Code != http.StatusUnauthorized {
		t.Fatalf("watcher dropped from v2 still accepted: %d", rec.Code)
	}

	rec := e.do(&ipad, "GET", "/hosts", "")
	want := `[{"name":"juno","addr":"100.64.0.2:7443","spki":"` + strings.Repeat("A", 43) + `","quiet":false,"label":"","state":"unknown","alerts":[]}]`
	if rec.Code != http.StatusOK || strings.TrimSpace(rec.Body.String()) != want {
		t.Fatalf("hosts after restart: %d %s", rec.Code, rec.Body)
	}

	var signed struct {
		Key, Nonce, Signature string
		Time                  int64
		Body                  []byte
	}
	json.Unmarshal(e.do(&ipad, "GET", "/hosts/signed", "").Body.Bytes(), &signed)
	signature, _ := base64.StdEncoding.DecodeString(signed.Signature)
	digest := sha256.Sum256(sign.Message(watchSPKI, "PUT", "/hosts", strconv.FormatInt(signed.Time, 10), signed.Nonce, signed.Body))
	if signed.Key != e.action.Key.ID || string(signed.Body) != hosts || !ecdsa.VerifyASN1(&e.action.Private.PublicKey, digest[:], signature) {
		t.Fatalf("signed hosts after restart: %+v", signed)
	}
}

func TestHealthReportsPush(t *testing.T) {
	for want, e := range map[string]*env{`"push":false`: newEnv(t).enrolled(), `"push":true`: newPollEnv(t, nil).env} {
		if rec := e.do(&e.read, "GET", "/health", ""); !strings.Contains(rec.Body.String(), `"push":false`) {
			t.Errorf("health %s, want no push before the key set has the watcher's key", rec.Body)
		}
		e.do(&e.action, "PUT", "/keyset", e.keyset(2, e.read.Key, e.action.Key, e.statusKey))
		if rec := e.do(&e.read, "GET", "/health", ""); !strings.Contains(rec.Body.String(), want) {
			t.Errorf("health %s, want %s", rec.Body, want)
		}
	}
}

func TestWatcherRefusesAnExposedAPNsKey(t *testing.T) {
	private, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	der, _ := x509.MarshalPKCS8PrivateKey(private)
	path := filepath.Join(t.TempDir(), "apns.p8")
	os.WriteFile(path, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}), 0o644)
	os.Chmod(path, 0o644)

	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	err := watch.Run(ctx, watch.Options{Name: "atlas", StateDir: t.TempDir(), APNsKeyPath: path, APNsKeyID: "ABC123DEFG"})
	if err == nil || !strings.Contains(err.Error(), "readable by group or others") {
		t.Fatalf("started with a world-readable APNs key: %v", err)
	}
}
