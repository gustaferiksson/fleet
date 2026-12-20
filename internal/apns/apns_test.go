package apns_test

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gustaferiksson/fleet/internal/apns"
)

type received struct {
	proto  int
	path   string
	header http.Header
	body   map[string]any
}

type fakeAPNs struct {
	mu       sync.Mutex
	requests []received
}

func (f *fakeAPNs) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	data, _ := io.ReadAll(r.Body)
	var body map[string]any
	json.Unmarshal(data, &body)

	f.mu.Lock()
	f.requests = append(f.requests, received{proto: r.ProtoMajor, path: r.URL.Path, header: r.Header.Clone(), body: body})
	f.mu.Unlock()

	token := r.URL.Path[strings.LastIndex(r.URL.Path, "/")+1:]
	if token == "gone" {
		w.WriteHeader(http.StatusGone)
		w.Write([]byte(`{"reason":"Unregistered","timestamp":1800000000000}`))
		return
	}
	if token == "bad" {
		w.WriteHeader(http.StatusBadRequest)
		w.Write([]byte(`{"reason":"BadDeviceToken"}`))
		return
	}
	if token == "wrongtopic" {
		w.WriteHeader(http.StatusBadRequest)
		w.Write([]byte(`{"reason":"DeviceTokenNotForTopic"}`))
		return
	}
	w.Header().Set("apns-id", "00000000-0000-0000-0000-000000000000")
}

func (f *fakeAPNs) last() received {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.requests[len(f.requests)-1]
}

type env struct {
	fake   *fakeAPNs
	key    *ecdsa.PrivateKey
	now    time.Time
	client *apns.Client
}

func newEnv(t *testing.T) *env {
	fake := &fakeAPNs{}
	ts := httptest.NewUnstartedServer(fake)
	ts.EnableHTTP2 = true
	ts.StartTLS()
	t.Cleanup(ts.Close)

	generated, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	der, _ := x509.MarshalPKCS8PrivateKey(generated)
	path := filepath.Join(t.TempDir(), "apns.p8")
	os.WriteFile(path, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}), 0o600)

	key, err := apns.LoadKey(path)
	if err != nil {
		t.Fatal(err)
	}

	e := &env{fake: fake, key: key, now: time.Unix(1_800_000_000, 0)}
	e.client = apns.New(apns.Options{
		Key:       key,
		KeyID:     "ABC123DEFG",
		TeamID:    "82K3YC8HVF",
		Topic:     "dev.gustaf.fleet",
		Endpoints: map[string]string{apns.Sandbox: ts.URL + "/sandbox", apns.Production: ts.URL + "/production"},
		HTTP:      ts.Client(),
		Now:       func() time.Time { return e.now },
	})
	return e
}

var failed = apns.Notification{
	Title:      "mainframe",
	Body:       "glance.service failed",
	Level:      apns.TimeSensitive,
	CollapseID: "mainframe/glance.service/service-failed",
	Data:       map[string]string{"host": "mainframe", "service": "glance.service", "alert": "service-failed", "state": "firing", "link": "fleet://host/mainframe/service/glance.service"},
}

func TestSendHeadersAndPayload(t *testing.T) {
	e := newEnv(t)

	if err := e.client.Send(context.Background(), apns.Sandbox, "abcd01", failed); err != nil {
		t.Fatal(err)
	}

	got := e.fake.last()
	if got.proto != 2 {
		t.Fatalf("HTTP/%d, want HTTP/2", got.proto)
	}
	if got.path != "/sandbox/3/device/abcd01" {
		t.Fatalf("path %s", got.path)
	}

	want := map[string]string{
		"apns-topic":       "dev.gustaf.fleet",
		"apns-push-type":   "alert",
		"apns-priority":    "10",
		"apns-collapse-id": "mainframe/glance.service/service-failed",
	}
	for name, value := range want {
		if got.header.Get(name) != value {
			t.Fatalf("%s = %q, want %q", name, got.header.Get(name), value)
		}
	}

	body, _ := json.Marshal(got.body)
	wantBody := `{"alert":"service-failed","aps":{"alert":{"body":"glance.service failed","title":"mainframe"},"interruption-level":"time-sensitive","sound":"default"},"host":"mainframe","link":"fleet://host/mainframe/service/glance.service","service":"glance.service","state":"firing"}`
	if string(body) != wantBody {
		t.Fatalf("payload\n%s\nwant\n%s", body, wantBody)
	}

	if err := e.client.Send(context.Background(), apns.Production, "abcd02", apns.Notification{Title: "mainframe", Body: "Rebooted", Level: apns.Passive, CollapseID: strings.Repeat("x", 65)}); err != nil {
		t.Fatal(err)
	}
	got = e.fake.last()
	if got.path != "/production/3/device/abcd02" {
		t.Fatalf("production path %s", got.path)
	}
	if aps := got.body["aps"].(map[string]any); aps["sound"] != nil || aps["interruption-level"] != "passive" {
		t.Fatalf("passive aps %v", aps)
	}
	if id := got.header.Get("apns-collapse-id"); len(id) > 64 {
		t.Fatalf("collapse id %d bytes", len(id))
	}
}

func TestProviderToken(t *testing.T) {
	e := newEnv(t)
	send := func() string {
		if err := e.client.Send(context.Background(), apns.Sandbox, "abcd01", failed); err != nil {
			t.Fatal(err)
		}
		return strings.TrimPrefix(e.fake.last().header.Get("authorization"), "bearer ")
	}

	first := send()
	verifyJWT(t, first, &e.key.PublicKey, e.now)

	e.now = e.now.Add(49 * time.Minute)
	if send() != first {
		t.Fatal("token refreshed before 50 minutes")
	}

	e.now = e.now.Add(2 * time.Minute)
	refreshed := send()
	if refreshed == first {
		t.Fatal("token not refreshed after 50 minutes")
	}
	verifyJWT(t, refreshed, &e.key.PublicKey, e.now)
}

func verifyJWT(t *testing.T, token string, pub *ecdsa.PublicKey, issued time.Time) {
	t.Helper()

	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		t.Fatalf("jwt %q", token)
	}

	var header, claims map[string]any
	decode := func(part string, into *map[string]any) {
		raw, err := base64.RawURLEncoding.DecodeString(part)
		if err != nil {
			t.Fatal(err)
		}
		json.Unmarshal(raw, into)
	}
	decode(parts[0], &header)
	decode(parts[1], &claims)

	if header["alg"] != "ES256" || header["kid"] != "ABC123DEFG" {
		t.Fatalf("header %v", header)
	}
	if claims["iss"] != "82K3YC8HVF" || claims["iat"] != float64(issued.Unix()) {
		t.Fatalf("claims %v", claims)
	}

	sig, _ := base64.RawURLEncoding.DecodeString(parts[2])
	if len(sig) != 64 {
		t.Fatalf("signature is %d bytes, want raw r||s", len(sig))
	}
	digest := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if !ecdsa.Verify(pub, digest[:], new(big.Int).SetBytes(sig[:32]), new(big.Int).SetBytes(sig[32:])) {
		t.Fatal("jwt signature does not verify")
	}
}

func TestDeadTokens(t *testing.T) {
	e := newEnv(t)

	for _, token := range []string{"gone", "bad"} {
		if err := e.client.Send(context.Background(), apns.Sandbox, token, failed); !errors.Is(err, apns.ErrBadToken) {
			t.Fatalf("%s: %v, want ErrBadToken", token, err)
		}
	}

	err := e.client.Send(context.Background(), apns.Sandbox, "wrongtopic", failed)
	if err == nil || errors.Is(err, apns.ErrBadToken) {
		t.Fatalf("wrongtopic: %v, want a plain error", err)
	}

	if err := e.client.Send(context.Background(), "staging", "abcd01", failed); err == nil {
		t.Fatal("unknown environment accepted")
	}
}
