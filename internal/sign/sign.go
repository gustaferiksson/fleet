package sign

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/gustaferiksson/fleet/internal/keys"
)

const (
	MaxSkew  = 60 * time.Second
	NonceTTL = 120 * time.Second
	MaxBody  = 1 << 20

	bodyWithin = 10 * time.Second
)

var ErrRole = errors.New("key does not have the role for this request")

func Message(target, method, uri, timestamp, nonce string, body []byte) []byte {
	sum := sha256.Sum256(body)
	return []byte(strings.Join([]string{"fleet-v1", target, method, uri, timestamp, nonce, hex.EncodeToString(sum[:])}, "\n"))
}

type Verifier struct {
	target string
	start  time.Time
	now    func() time.Time

	mu     sync.Mutex
	nonces map[string]time.Time
}

func NewVerifier(target string, now func() time.Time) *Verifier {
	return &Verifier{target: target, start: now(), now: now, nonces: map[string]time.Time{}}
}

func (v *Verifier) Verify(w http.ResponseWriter, r *http.Request, current func() keys.Set, roles ...keys.Role) (keys.Key, error) {
	id := r.Header.Get("Fleet-Key")
	timestamp := r.Header.Get("Fleet-Time")
	nonce := r.Header.Get("Fleet-Nonce")
	signature := r.Header.Get("Fleet-Signature")

	if _, ok := current().Find(id); !ok {
		return keys.Key{}, errors.New("unknown key")
	}

	connection := http.NewResponseController(w)
	connection.SetReadDeadline(time.Now().Add(bodyWithin))
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, MaxBody))
	if err != nil {
		return keys.Key{}, fmt.Errorf("reading body: %w", err)
	}
	connection.SetReadDeadline(time.Time{})
	r.Body = io.NopCloser(bytes.NewReader(body))

	// The key can be revoked while the body arrives.
	key, ok := current().Find(id)
	if !ok {
		return keys.Key{}, errors.New("unknown key")
	}

	seconds, err := strconv.ParseInt(timestamp, 10, 64)
	if err != nil {
		return keys.Key{}, errors.New("Fleet-Time is not Unix seconds")
	}

	at := time.Unix(seconds, 0)
	now := v.now()
	if at.Before(now.Add(-MaxSkew)) || at.After(now.Add(MaxSkew)) {
		return keys.Key{}, fmt.Errorf("clock skew over %s (server time %d)", MaxSkew, now.Unix())
	}
	if started := now.Add(-now.Sub(v.start)); at.Before(started.Truncate(time.Second)) {
		return keys.Key{}, errors.New("request is older than the server")
	}

	if raw, err := base64.RawURLEncoding.DecodeString(nonce); err != nil || len(raw) != 16 {
		return keys.Key{}, errors.New("Fleet-Nonce must be 16 bytes, base64url")
	}

	sig, err := base64.StdEncoding.DecodeString(signature)
	if err != nil {
		return keys.Key{}, errors.New("Fleet-Signature is not base64")
	}

	pub, err := key.PublicKey()
	if err != nil {
		return keys.Key{}, err
	}

	digest := sha256.Sum256(Message(v.target, r.Method, r.RequestURI, timestamp, nonce, body))
	if !ecdsa.VerifyASN1(pub, digest[:], sig) {
		return keys.Key{}, errors.New("signature does not verify")
	}

	if !slices.Contains(roles, key.Role) {
		return keys.Key{}, ErrRole
	}

	if !v.useNonce(nonce, now) {
		return keys.Key{}, errors.New("nonce already used")
	}
	return key, nil
}

func (v *Verifier) useNonce(nonce string, now time.Time) bool {
	v.mu.Lock()
	defer v.mu.Unlock()

	for n, seen := range v.nonces {
		if now.Sub(seen) > NonceTTL {
			delete(v.nonces, n)
		}
	}

	if _, used := v.nonces[nonce]; used {
		return false
	}
	v.nonces[nonce] = now
	return true
}
