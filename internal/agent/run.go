package agent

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
	"log"
	"math/big"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"time"

	"github.com/gustaferiksson/fleet/internal/approvals"
	"github.com/gustaferiksson/fleet/internal/keys"
)

type Paths struct {
	State       string
	UpdateState string
	Socket      string
}

func Run(ctx context.Context, cfg Config, paths Paths, host Host, version string) error {
	key, err := loadOrCreateKey(filepath.Join(paths.State, "tls-key.pem"))
	if err != nil {
		return err
	}

	cert, spkiID, err := selfSignedCert(key, cfg.Name)
	if err != nil {
		return err
	}

	var approver Approver
	var relay *approvals.Relay
	if cfg.Approvals {
		relay = approvals.NewRelay(filepath.Join(paths.State, "approvals.json"))
		approver = relay
	}

	srv, err := NewServer(Options{
		Name:           cfg.Name,
		Listen:         cfg.Listen,
		Version:        version,
		StateDir:       paths.State,
		UpdateStateDir: paths.UpdateState,
		SPKIID:         spkiID,
		Host:           host,
		Approver:       approver,
		Now:            time.Now,
		Dial:           new(net.Dialer).DialContext,
	})
	if err != nil {
		return err
	}
	srv.recordVersion()
	if relay != nil {
		go relay.Run(ctx, srv.recordDialog)
	}

	control, err := listenControl(paths.Socket)
	if err != nil {
		return err
	}

	// The updater and fleet enroll use the control socket, also while the overlay address is missing.
	errs := make(chan error, 2)
	controlServer := &http.Server{Handler: srv.ControlHandler(), ReadHeaderTimeout: 10 * time.Second}
	defer controlServer.Close()
	go func() { errs <- controlServer.Serve(control) }()

	network, err := listen(ctx, cfg.Listen)
	if err != nil {
		return err
	}

	serveCtx, stopServing := context.WithCancel(context.WithoutCancel(ctx))
	defer stopServing()

	apiServer := &http.Server{
		Handler:           srv.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       2 * time.Minute,
		TLSConfig:         &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS13},
		BaseContext:       func(net.Listener) context.Context { return serveCtx },
	}

	go func() { errs <- apiServer.ServeTLS(network, "", "") }()
	go srv.recordSamples(serveCtx)

	select {
	case <-ctx.Done():
	case err = <-errs:
	}

	shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	if ctx.Err() != nil {
		systemDown, checkErr := host.ShuttingDown(shutdownCtx)
		if checkErr != nil {
			log.Printf("checking for a system shutdown: %v", checkErr)
		}
		if systemDown {
			srv.announceShutdown()
		}
	}

	stopServing()
	srv.saveSamples()
	controlServer.Shutdown(shutdownCtx)
	apiServer.Shutdown(shutdownCtx)
	return err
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
	if !ok {
		return nil, errors.New(path + ": not an ECDSA key")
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
