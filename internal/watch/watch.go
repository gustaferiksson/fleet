package watch

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"time"

	"github.com/gustaferiksson/fleet/internal/apns"
	"github.com/gustaferiksson/fleet/internal/keys"
	"github.com/gustaferiksson/fleet/internal/lan"
)

const (
	apnsTeamID = "82K3YC8HVF"
	apnsTopic  = "dev.gustaf.fleet"
)

type Config struct {
	Listen    string `json:"listen"`
	APNsKeyID string `json:"apnsKeyId,omitempty"`
	Primary   *Peer  `json:"primary,omitempty"`
}

type Options struct {
	Name        string
	Version     string
	Listen      string
	StateDir    string
	Socket      string
	APNsKeyPath string
	APNsKeyID   string
	Primary     *Peer
	Now         func() time.Time
	Dial        lan.DialFunc
}

func Run(ctx context.Context, opts Options) error {
	push, err := newPushClient(opts)
	if err != nil {
		return err
	}

	tlsKey, err := loadOrCreateKey(filepath.Join(opts.StateDir, "watch-tls-key.pem"))
	if err != nil {
		return err
	}

	cert, spkiID, err := selfSignedCert(tlsKey, opts.Name)
	if err != nil {
		return err
	}

	srv, err := NewServer(opts, spkiID, push)
	if err != nil {
		return err
	}

	control, err := listenControl(opts.Socket)
	if err != nil {
		return err
	}

	// The updater and fleet enroll use the control socket, also while the overlay address is missing.
	errs := make(chan error, 2)
	controlServer := &http.Server{Handler: srv.ControlHandler(), ReadHeaderTimeout: 10 * time.Second}
	defer controlServer.Close()
	go func() { errs <- controlServer.Serve(control) }()

	network, err := listen(ctx, opts.Listen)
	if err != nil {
		return err
	}

	apiServer := &http.Server{
		Handler:           srv.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       2 * time.Minute,
		TLSConfig:         &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS13},
		BaseContext:       func(net.Listener) context.Context { return ctx },
	}

	go func() { errs <- apiServer.ServeTLS(network, "", "") }()
	go srv.Monitor(ctx)

	select {
	case <-ctx.Done():
	case err = <-errs:
	}

	shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	controlServer.Shutdown(shutdownCtx)
	apiServer.Shutdown(shutdownCtx)
	return err
}

func newPushClient(opts Options) (Pusher, error) {
	if opts.APNsKeyID == "" {
		return nil, nil
	}

	info, err := os.Stat(opts.APNsKeyPath)
	if err != nil {
		return nil, err
	}
	if info.Mode().Perm()&0o077 != 0 {
		return nil, fmt.Errorf("%s is readable by group or others (%v); make it root-owned with mode 0600", opts.APNsKeyPath, info.Mode().Perm())
	}

	path := opts.APNsKeyPath
	if dir := os.Getenv("CREDENTIALS_DIRECTORY"); dir != "" {
		path = filepath.Join(dir, "apns.p8")
	}

	key, err := apns.LoadKey(path)
	if err != nil {
		return nil, err
	}
	return apns.New(apns.Options{Key: key, KeyID: opts.APNsKeyID, TeamID: apnsTeamID, Topic: apnsTopic}), nil
}

func listenControl(path string) (net.Listener, error) {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return nil, err
	}
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}

	l, err := net.Listen("unix", path)
	if err != nil {
		return nil, err
	}

	if err := os.Chmod(path, 0o600); err != nil {
		l.Close()
		return nil, err
	}
	return l, nil
}

func loadOrCreateKey(path string) (*ecdsa.PrivateKey, error) {
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return createKey(path)
	}
	if err != nil {
		return nil, err
	}

	block, _ := pem.Decode(data)
	if block == nil {
		return nil, errors.New(path + ": no PEM block")
	}

	parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, err
	}

	key, ok := parsed.(*ecdsa.PrivateKey)
	if !ok || key.Curve != elliptic.P256() {
		return nil, errors.New(path + ": not a P-256 key")
	}
	return key, nil
}

func createKey(path string) (*ecdsa.PrivateKey, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, err
	}

	der, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		return nil, err
	}

	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return nil, err
	}
	if err := os.WriteFile(path, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}), 0o600); err != nil {
		return nil, err
	}
	return key, nil
}

func selfSignedCert(key *ecdsa.PrivateKey, name string) (tls.Certificate, string, error) {
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 128))
	if err != nil {
		return tls.Certificate{}, "", err
	}

	now := time.Now()
	template := &x509.Certificate{
		SerialNumber: serial,
		Subject:      pkix.Name{CommonName: name},
		DNSNames:     []string{name},
		NotBefore:    now.Add(-time.Hour),
		NotAfter:     now.AddDate(10, 0, 0),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}

	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		return tls.Certificate{}, "", err
	}

	spki, err := x509.MarshalPKIXPublicKey(&key.PublicKey)
	if err != nil {
		return tls.Certificate{}, "", err
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}, keys.ID(spki), nil
}
