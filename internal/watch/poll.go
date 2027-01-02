package watch

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/gustaferiksson/fleet/internal/apns"
	"github.com/gustaferiksson/fleet/internal/keys"
	"github.com/gustaferiksson/fleet/internal/sign"
)

const (
	sweepInterval  = 10 * time.Minute
	requestTimeout = 10 * time.Second
	maxStatusBytes = 4 << 20
)

func (s *Server) Poll(ctx context.Context) {
	s.mu.Lock()
	hosts := slices.Clone(s.state.Hosts)
	s.mu.Unlock()

	statuses := make([]*agentStatus, len(hosts))
	var wg sync.WaitGroup
	for i, host := range hosts {
		wg.Go(func() { statuses[i] = s.fetchStatus(ctx, host) })
	}
	wg.Wait()

	for i, host := range hosts {
		if statuses[i] == nil {
			s.notify(ctx, s.miss(ctx, host, false))
			continue
		}
		s.notify(ctx, s.observeHost(host, func(st *hostState, now time.Time) []Event { return st.observe(host.Name, statuses[i], now) }))
		s.pushKeyset(ctx, host, statuses[i].KeysetVersion)
	}
}

func (s *Server) fetchStatus(ctx context.Context, host Peer) *agentStatus {
	var status agentStatus
	if err := s.call(ctx, http.MethodGet, host, "/status", nil, &status); err != nil {
		log.Printf("poll %s: %v", host.Name, err)
		return nil
	}
	return &status
}

func (s *Server) observeHost(host Peer, observe func(st *hostState, now time.Time) []Event) []Event {
	s.mu.Lock()
	defer s.mu.Unlock()

	st := s.state.HostStates[host.Name]
	if st == nil {
		return nil
	}

	now, bootID := s.opts.Now(), st.BootID
	events := observe(st, now)
	if st.knocked && st.Failures == 0 {
		st.knocked, st.knockAt = false, now.Add(host.sleepPause())
	}
	if st.BootID != bootID {
		st.knockAt = time.Time{}
	}
	events = slices.DeleteFunc(events, func(e Event) bool { return st.floods(e.Alert.Kind, now) })
	if host.Quiet {
		events = slices.DeleteFunc(events, func(e Event) bool { return e.Alert.Kind == Unreachable })
	}
	for i := range events {
		events[i].Label = host.Label
	}
	s.lastPoll = now
	if !s.sending {
		for _, event := range events {
			s.state.Held = append(s.state.Held, heldEvent{Event: event, At: now})
		}
		events = nil
	}
	if err := s.saveLocked(); err != nil {
		log.Printf("saving watch state: %v", err)
	}
	return events
}

func (s *Server) pushKeyset(ctx context.Context, host Peer, reported int) {
	s.mu.Lock()
	keyset := s.state.Keyset
	s.mu.Unlock()

	if reported >= keyset.Version {
		return
	}

	body, err := json.Marshal(keyset)
	if err != nil {
		log.Printf("key set for %s: %v", host.Name, err)
		return
	}
	if err := s.call(ctx, http.MethodPut, host, "/keyset", body, nil); err != nil {
		log.Printf("key set v%d to %s: %v", keyset.Version, host.Name, err)
	}
}

func (s *Server) notify(ctx context.Context, events []Event) {
	if len(events) == 0 {
		return
	}

	s.record(events)
	if s.push == nil {
		return
	}

	s.mu.Lock()
	devices := slices.Clone(s.state.Devices)
	s.mu.Unlock()

	var dead []string
	for _, device := range devices {
		for _, event := range events {
			// A Mac already shows its own dialogs.
			if event.Alert.Kind == NeedsApproval && event.Host == device.Host {
				continue
			}

			err := s.push.Send(ctx, device.Environment, device.Token, event.notification())
			if errors.Is(err, apns.ErrBadToken) {
				dead = append(dead, device.Token)
				break
			}
			if err != nil {
				log.Printf("push %s to %s…: %v", event.Alert.Kind, device.Token[:8], err)
				continue
			}
			log.Printf("push %s %s to %s… sent", event.Alert.Kind, event.Alert.Service, device.Token[:8])
		}
	}

	if len(dead) == 0 {
		return
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	s.state.Devices = slices.DeleteFunc(s.state.Devices, func(d Device) bool { return slices.Contains(dead, d.Token) })
	if err := s.saveLocked(); err != nil {
		log.Printf("saving watch state: %v", err)
	}
}

func (s *Server) call(ctx context.Context, method string, peer Peer, path string, body []byte, out any) error {
	ctx, cancel := context.WithTimeout(ctx, requestTimeout)
	defer cancel()

	req, err := http.NewRequestWithContext(ctx, method, "https://"+peer.Addr+path, bytes.NewReader(body))
	if err != nil {
		return err
	}
	if err := s.signRequest(req, peer.SPKI, body); err != nil {
		return err
	}

	resp, err := pinnedClient(peer.SPKI).Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()

	if resp.StatusCode/100 != 2 {
		message, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		return fmt.Errorf("%s %s: %s %s", method, path, resp.Status, strings.TrimSpace(string(message)))
	}
	if out == nil {
		return nil
	}
	return json.NewDecoder(io.LimitReader(resp.Body, maxStatusBytes)).Decode(out)
}

func (s *Server) signRequest(r *http.Request, target string, body []byte) error {
	nonce := make([]byte, 16)
	rand.Read(nonce)

	encodedNonce := base64.RawURLEncoding.EncodeToString(nonce)
	timestamp := strconv.FormatInt(s.opts.Now().Unix(), 10)
	digest := sha256.Sum256(sign.Message(target, r.Method, r.URL.RequestURI(), timestamp, encodedNonce, body))
	signature, err := ecdsa.SignASN1(rand.Reader, s.statusKey, digest[:])
	if err != nil {
		return err
	}

	r.Header.Set("Fleet-Key", s.statusID.ID)
	r.Header.Set("Fleet-Time", timestamp)
	r.Header.Set("Fleet-Nonce", encodedNonce)
	r.Header.Set("Fleet-Signature", base64.StdEncoding.EncodeToString(signature))
	return nil
}

func pinnedClient(spki string) *http.Client {
	refuseRedirect := func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	return &http.Client{CheckRedirect: refuseRedirect, Transport: &http.Transport{
		DisableKeepAlives:     true,
		ForceAttemptHTTP2:     true,
		DialContext:           (&net.Dialer{Timeout: requestTimeout}).DialContext,
		TLSHandshakeTimeout:   requestTimeout,
		ResponseHeaderTimeout: requestTimeout,
		TLSClientConfig: &tls.Config{
			MinVersion:         tls.VersionTLS13,
			InsecureSkipVerify: true,
			VerifyConnection: func(cs tls.ConnectionState) error {
				if len(cs.PeerCertificates) == 0 || keys.ID(cs.PeerCertificates[0].RawSubjectPublicKeyInfo) != spki {
					return errors.New("server key does not match the pinned SPKI")
				}
				return nil
			},
		},
	}}
}
