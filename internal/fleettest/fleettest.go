package fleettest

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"io"
	"net/http"
	"strconv"
	"time"

	"github.com/gustaferiksson/fleet/internal/keys"
	"github.com/gustaferiksson/fleet/internal/sign"
)

type Signer struct {
	Key     keys.Key
	Private *ecdsa.PrivateKey
}

func NewSigner(role keys.Role, label string) Signer {
	private, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		panic(err)
	}

	spki, err := x509.MarshalPKIXPublicKey(&private.PublicKey)
	if err != nil {
		panic(err)
	}

	key := keys.Key{ID: keys.ID(spki), SPKI: base64.StdEncoding.EncodeToString(spki), Role: role, Label: label}
	return Signer{Key: key, Private: private}
}

func (s Signer) Sign(message []byte) string {
	digest := sha256.Sum256(message)
	sig, err := ecdsa.SignASN1(rand.Reader, s.Private, digest[:])
	if err != nil {
		panic(err)
	}
	return base64.StdEncoding.EncodeToString(sig)
}

func (s Signer) SignSet(version int, members ...Signer) keys.Set {
	set := keys.Set{Version: version, SignedBy: s.Key.ID}
	for _, m := range members {
		set.Keys = append(set.Keys, m.Key)
	}
	set.Signature = s.Sign(set.Message())
	return set
}

func (s Signer) SignRequest(r *http.Request, target string, at time.Time) {
	if r.Body == nil {
		r.Body = http.NoBody
	}

	body, err := io.ReadAll(r.Body)
	if err != nil {
		panic(err)
	}
	r.Body = io.NopCloser(bytes.NewReader(body))

	nonce := make([]byte, 16)
	rand.Read(nonce)

	encodedNonce := base64.RawURLEncoding.EncodeToString(nonce)
	timestamp := strconv.FormatInt(at.Unix(), 10)
	r.Header.Set("Fleet-Key", s.Key.ID)
	r.Header.Set("Fleet-Time", timestamp)
	r.Header.Set("Fleet-Nonce", encodedNonce)
	r.Header.Set("Fleet-Signature", s.Sign(sign.Message(target, r.Method, r.URL.RequestURI(), timestamp, encodedNonce, body)))
}
