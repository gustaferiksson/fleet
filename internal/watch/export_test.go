package watch

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"slices"
	"time"
)

func NewIdentity(name string) (tls.Certificate, string) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		panic(err)
	}

	cert, spki, err := selfSignedCert(key, name)
	if err != nil {
		panic(err)
	}
	return cert, spki
}

func SetStreamTiming(silence, reconnect time.Duration) (restore func()) {
	previousSilence, previousDelays := heartbeatTimeout, slices.Clone(reconnectDelays)
	heartbeatTimeout = silence
	reconnectDelays = []time.Duration{reconnect}
	return func() { heartbeatTimeout, reconnectDelays = previousSilence, previousDelays }
}
