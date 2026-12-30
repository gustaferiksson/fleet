package keys

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"unicode"
)

type Role string

const (
	Read   Role = "read"
	Action Role = "action"
	Status Role = "status"
)

type Key struct {
	ID    string `json:"id"`
	SPKI  string `json:"spki"`
	Role  Role   `json:"role"`
	Label string `json:"label"`
}

type Set struct {
	Version   int    `json:"version"`
	Keys      []Key  `json:"keys"`
	SignedBy  string `json:"signedBy"`
	Signature string `json:"signature"`
}

var ErrStale = errors.New("key set version is not newer than the current one")

func ID(spki []byte) string {
	sum := sha256.Sum256(spki)
	return base64.RawURLEncoding.EncodeToString(sum[:])
}

func (k Key) PublicKey() (*ecdsa.PublicKey, error) {
	der, err := base64.StdEncoding.DecodeString(k.SPKI)
	if err != nil {
		return nil, fmt.Errorf("key %s: spki is not base64: %w", k.ID, err)
	}
	if base64.StdEncoding.EncodeToString(der) != k.SPKI {
		return nil, fmt.Errorf("key %s: spki is not canonical base64", k.ID)
	}

	parsed, err := x509.ParsePKIXPublicKey(der)
	if err != nil {
		return nil, fmt.Errorf("key %s: %w", k.ID, err)
	}

	pub, ok := parsed.(*ecdsa.PublicKey)
	if !ok || pub.Curve != elliptic.P256() {
		return nil, fmt.Errorf("key %s: not a P-256 key", k.ID)
	}

	if ID(der) != k.ID {
		return nil, fmt.Errorf("key %s: id does not match its spki", k.ID)
	}
	return pub, nil
}

func (k Key) Verify(message []byte, signature string) error {
	pub, err := k.PublicKey()
	if err != nil {
		return err
	}

	sig, err := base64.StdEncoding.DecodeString(signature)
	if err != nil {
		return errors.New("signature is not base64")
	}

	digest := sha256.Sum256(message)
	if !ecdsa.VerifyASN1(pub, digest[:], sig) {
		return errors.New("signature does not verify")
	}
	return nil
}

func (s Set) Find(id string) (Key, bool) {
	for _, k := range s.Keys {
		if k.ID == id {
			return k, true
		}
	}
	return Key{}, false
}

func (s Set) Message() []byte {
	lines := []string{"fleet-keyset-v1", strconv.Itoa(s.Version)}
	for _, k := range s.Keys {
		lines = append(lines, k.ID, k.SPKI, string(k.Role), k.Label)
	}
	return []byte(strings.Join(lines, "\n"))
}

func Accept(current, next Set) error {
	if next.Version <= current.Version {
		return ErrStale
	}
	return next.verify(current)
}

func AcceptEnrollment(next Set) error {
	return next.verify(next)
}

func (s Set) verify(signers Set) error {
	if err := s.validate(); err != nil {
		return err
	}

	signer, ok := signers.Find(s.SignedBy)
	if !ok || signer.Role != Action {
		return errors.New("key set is not signed by a known action key")
	}
	return signer.Verify(s.Message(), s.Signature)
}

func (s Set) validate() error {
	if s.Version < 1 {
		return errors.New("key set version must be at least 1")
	}

	seen := map[string]bool{}
	for _, k := range s.Keys {
		if k.Role != Read && k.Role != Action && k.Role != Status {
			return fmt.Errorf("key %s: unknown role %q", k.ID, k.Role)
		}
		if strings.ContainsFunc(k.Label, unicode.IsControl) {
			return fmt.Errorf("key %s: label has control characters", k.ID)
		}
		if _, err := k.PublicKey(); err != nil {
			return err
		}
		if seen[k.ID] {
			return fmt.Errorf("key %s: duplicate id", k.ID)
		}
		seen[k.ID] = true
	}
	return nil
}
