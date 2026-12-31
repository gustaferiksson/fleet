package apns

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
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"sync"
	"time"
)

const (
	Sandbox    = "sandbox"
	Production = "production"

	tokenLifetime   = 50 * time.Minute
	maxCollapseID   = 64
	maxReplyPayload = 4096
)

type Level string

const (
	Passive       Level = "passive"
	Active        Level = "active"
	TimeSensitive Level = "time-sensitive"
)

var ErrBadToken = errors.New("apns: device token is no longer valid")

var appleEndpoints = map[string]string{
	Sandbox:    "https://api.sandbox.push.apple.com",
	Production: "https://api.push.apple.com",
}

type Notification struct {
	Title      string
	Body       string
	Level      Level
	CollapseID string
	WakesApp   bool
	Data       map[string]string
}

type Options struct {
	Key       *ecdsa.PrivateKey
	KeyID     string
	TeamID    string
	Topic     string
	Endpoints map[string]string
	HTTP      *http.Client
	Now       func() time.Time
}

type Client struct {
	opts Options

	mu       sync.Mutex
	jwt      string
	issuedAt time.Time
}

func New(opts Options) *Client {
	if opts.Endpoints == nil {
		opts.Endpoints = appleEndpoints
	}
	if opts.HTTP == nil {
		opts.HTTP = &http.Client{Timeout: 30 * time.Second}
	}
	if opts.Now == nil {
		opts.Now = time.Now
	}
	return &Client{opts: opts}
}

func LoadKey(path string) (*ecdsa.PrivateKey, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}

	block, _ := pem.Decode(data)
	if block == nil {
		return nil, errors.New(path + ": no PEM block")
	}

	parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}

	key, ok := parsed.(*ecdsa.PrivateKey)
	if !ok || key.Curve != elliptic.P256() {
		return nil, errors.New(path + ": not a P-256 key")
	}
	return key, nil
}

func (c *Client) Send(ctx context.Context, environment, token string, n Notification) error {
	base, ok := c.opts.Endpoints[environment]
	if !ok {
		return fmt.Errorf("apns: unknown environment %q", environment)
	}

	body, err := json.Marshal(payload(n))
	if err != nil {
		return err
	}

	jwt, err := c.providerToken()
	if err != nil {
		return err
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, base+"/3/device/"+url.PathEscape(token), bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("authorization", "bearer "+jwt)
	req.Header.Set("apns-topic", c.opts.Topic)
	req.Header.Set("apns-push-type", "alert")
	req.Header.Set("apns-priority", "10")
	req.Header.Set("apns-collapse-id", collapseID(n.CollapseID))

	resp, err := c.opts.HTTP.Do(req)
	if err != nil {
		return fmt.Errorf("apns: %w", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode == http.StatusOK {
		return nil
	}

	var reply struct {
		Reason string `json:"reason"`
	}
	json.NewDecoder(io.LimitReader(resp.Body, maxReplyPayload)).Decode(&reply)

	if resp.StatusCode == http.StatusGone || reply.Reason == "BadDeviceToken" {
		return fmt.Errorf("%w (%d %s)", ErrBadToken, resp.StatusCode, reply.Reason)
	}
	if reply.Reason == "ExpiredProviderToken" {
		c.resetToken()
	}
	return fmt.Errorf("apns: %d %s", resp.StatusCode, reply.Reason)
}

func payload(n Notification) map[string]any {
	aps := map[string]any{
		"alert":              map[string]string{"title": n.Title, "body": n.Body},
		"interruption-level": n.Level,
	}
	if n.Level != Passive {
		aps["sound"] = "default"
	}
	if n.WakesApp {
		aps["content-available"] = 1
	}

	p := map[string]any{"aps": aps}
	for k, v := range n.Data {
		p[k] = v
	}
	return p
}

func collapseID(id string) string {
	if len(id) <= maxCollapseID {
		return id
	}
	sum := sha256.Sum256([]byte(id))
	return base64.RawURLEncoding.EncodeToString(sum[:])
}

func (c *Client) providerToken() (string, error) {
	c.mu.Lock()
	defer c.mu.Unlock()

	now := c.opts.Now()
	if c.jwt != "" && now.Sub(c.issuedAt) < tokenLifetime {
		return c.jwt, nil
	}

	header, err := json.Marshal(map[string]string{"alg": "ES256", "kid": c.opts.KeyID})
	if err != nil {
		return "", err
	}
	claims, err := json.Marshal(map[string]any{"iss": c.opts.TeamID, "iat": now.Unix()})
	if err != nil {
		return "", err
	}

	signingInput := base64.RawURLEncoding.EncodeToString(header) + "." + base64.RawURLEncoding.EncodeToString(claims)
	digest := sha256.Sum256([]byte(signingInput))
	r, s, err := ecdsa.Sign(rand.Reader, c.opts.Key, digest[:])
	if err != nil {
		return "", err
	}

	signature := make([]byte, 64)
	r.FillBytes(signature[:32])
	s.FillBytes(signature[32:])

	c.jwt = signingInput + "." + base64.RawURLEncoding.EncodeToString(signature)
	c.issuedAt = now
	return c.jwt, nil
}

func (c *Client) resetToken() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.jwt = ""
}
