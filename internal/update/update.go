package update

import (
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"time"
)

const (
	LatestURL     = "https://github.com/gustaferiksson/fleet/releases/latest/download/"
	minAge        = 24 * time.Hour
	watcherMinAge = 48 * time.Hour
	maxManifest   = 1 << 20
	maxBinary     = 256 << 20
	stateFile     = "update.json"
)

var PublicKey = func() ed25519.PublicKey {
	key, _ := base64.StdEncoding.DecodeString("HFNShxUr5dA1W8ElWrNeWnlD/91nqZbrmgt6x9WNM2w=")
	return key
}()

var ErrSkip = errors.New("no update")

type Manifest struct {
	Version   string    `json:"version"`
	Published time.Time `json:"published"`
	Binaries  []Binary  `json:"binaries"`
}

type Binary struct {
	OS     string `json:"os"`
	Arch   string `json:"arch"`
	SHA256 string `json:"sha256"`
	URL    string `json:"url"`
}

type Policy struct {
	Current     string
	Failed      string
	OS          string
	Arch        string
	Now         time.Time
	Watcher     bool
	Immediately bool
}

type Options struct {
	Binary        string
	StateDir      string
	Version       string
	Watcher       bool
	Immediately   bool
	CheckOnly     bool
	BaseURL       string
	Key           ed25519.PublicKey
	Client        *http.Client
	Now           func() time.Time
	Restart       func(ctx context.Context) error
	Healthy       func(ctx context.Context, version string) error
	HealthTimeout time.Duration
	Log           io.Writer
}

func Verify(manifest, signature []byte, key ed25519.PublicKey) (Manifest, error) {
	if !ed25519.Verify(key, manifest, signature) {
		return Manifest{}, errors.New("manifest signature does not verify")
	}

	var m Manifest
	if err := json.Unmarshal(manifest, &m); err != nil {
		return Manifest{}, fmt.Errorf("manifest: %w", err)
	}
	if _, err := parseVersion(m.Version); err != nil {
		return Manifest{}, fmt.Errorf("manifest: %w", err)
	}
	if m.Published.IsZero() {
		return Manifest{}, errors.New("manifest: published is missing")
	}

	for _, b := range m.Binaries {
		sum, err := hex.DecodeString(b.SHA256)
		if err != nil || len(sum) != sha256.Size {
			return Manifest{}, fmt.Errorf("manifest: %s/%s: sha256 %q is not a SHA-256 hex digest", b.OS, b.Arch, b.SHA256)
		}
		if !strings.HasPrefix(b.URL, "https://") {
			return Manifest{}, fmt.Errorf("manifest: %s/%s: url %q is not https", b.OS, b.Arch, b.URL)
		}
	}
	return m, nil
}

func Decide(m Manifest, p Policy) (Binary, error) {
	current, err := parseVersion(p.Current)
	if err != nil {
		return Binary{}, fmt.Errorf("running version: %w", err)
	}
	latest, err := parseVersion(m.Version)
	if err != nil {
		return Binary{}, err
	}

	if slices.Compare(latest[:], current[:]) <= 0 {
		return Binary{}, fmt.Errorf("%w: %s is up to date (latest release %s)", ErrSkip, p.Current, m.Version)
	}

	i := slices.IndexFunc(m.Binaries, func(b Binary) bool { return b.OS == p.OS && b.Arch == p.Arch })
	if i < 0 {
		return Binary{}, fmt.Errorf("release %s has no binary for %s/%s", m.Version, p.OS, p.Arch)
	}
	if p.Immediately {
		return m.Binaries[i], nil
	}

	if m.Version == p.Failed {
		return Binary{}, fmt.Errorf("%w: %s failed and was rolled back; run fleet update --now to try it again", ErrSkip, m.Version)
	}

	wait := minAge
	if p.Watcher {
		wait = watcherMinAge
	}
	if age := p.Now.Sub(m.Published); age < wait {
		return Binary{}, fmt.Errorf("%w: %s is %s old, waiting until it is %s old (--now skips the wait)", ErrSkip, m.Version, age.Round(time.Minute), wait)
	}
	return m.Binaries[i], nil
}

func Run(ctx context.Context, opts Options) error {
	m, err := fetchManifest(ctx, opts)
	if err != nil {
		return err
	}

	bin, err := Decide(m, Policy{
		Current:     opts.Version,
		Failed:      FailedVersion(opts.StateDir),
		OS:          runtime.GOOS,
		Arch:        runtime.GOARCH,
		Now:         opts.Now(),
		Watcher:     opts.Watcher,
		Immediately: opts.Immediately,
	})
	if err != nil {
		return err
	}
	if opts.CheckOnly {
		fmt.Fprintf(opts.Log, "%s would update to %s\n", opts.Version, m.Version)
		return nil
	}

	fmt.Fprintf(opts.Log, "updating %s to %s\n", opts.Version, m.Version)
	if err := download(ctx, opts.Client, bin, opts.Binary+".new"); err != nil {
		return err
	}
	if err := swap(opts.Binary); err != nil {
		return err
	}

	if err := opts.Restart(ctx); err != nil {
		return rollback(ctx, opts, m.Version, err)
	}
	if err := awaitHealthy(ctx, opts, m.Version); err != nil {
		return rollback(ctx, opts, m.Version, err)
	}

	fmt.Fprintf(opts.Log, "updated to %s\n", m.Version)
	return clearFailed(opts.StateDir)
}

func FailedVersion(stateDir string) string {
	data, err := os.ReadFile(filepath.Join(stateDir, stateFile))
	if err != nil {
		return ""
	}

	var state struct {
		FailedUpdate string `json:"failedUpdate"`
	}
	json.Unmarshal(data, &state)
	return state.FailedUpdate
}

func fetchManifest(ctx context.Context, opts Options) (Manifest, error) {
	manifest, err := fetch(ctx, opts.Client, opts.BaseURL+"manifest.json", maxManifest)
	if err != nil {
		return Manifest{}, err
	}
	signature, err := fetch(ctx, opts.Client, opts.BaseURL+"manifest.sig", ed25519.SignatureSize+1)
	if err != nil {
		return Manifest{}, err
	}
	return Verify(manifest, signature, opts.Key)
}

func fetch(ctx context.Context, client *http.Client, url string, limit int64) ([]byte, error) {
	resp, err := get(ctx, client, url)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	data, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil {
		return nil, fmt.Errorf("%s: %w", url, err)
	}
	if int64(len(data)) > limit {
		return nil, fmt.Errorf("%s: larger than %d bytes", url, limit)
	}
	return data, nil
}

func get(ctx context.Context, client *http.Client, url string) (*http.Response, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}

	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != http.StatusOK {
		resp.Body.Close()
		return nil, fmt.Errorf("%s: %s", url, resp.Status)
	}
	return resp, nil
}

func download(ctx context.Context, client *http.Client, bin Binary, path string) error {
	resp, err := get(ctx, client, bin.URL)
	if err != nil {
		return err
	}
	defer resp.Body.Close()

	f, err := os.OpenFile(path, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o755)
	if err != nil {
		return err
	}
	hash := sha256.New()
	_, copyErr := io.Copy(io.MultiWriter(f, hash), io.LimitReader(resp.Body, maxBinary))
	if err := errors.Join(copyErr, f.Chmod(0o755), f.Sync(), f.Close()); err != nil {
		os.Remove(path)
		return fmt.Errorf("%s: %w", bin.URL, err)
	}

	if got := hex.EncodeToString(hash.Sum(nil)); got != bin.SHA256 {
		os.Remove(path)
		return fmt.Errorf("%s: sha256 %s, manifest says %s", bin.URL, got, bin.SHA256)
	}
	return nil
}

func swap(binary string) error {
	prev := binary + ".prev"
	if err := os.Remove(prev); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if err := os.Link(binary, prev); err != nil {
		return err
	}
	return os.Rename(binary+".new", binary)
}

func awaitHealthy(ctx context.Context, opts Options, version string) error {
	ctx, cancel := context.WithTimeout(ctx, opts.HealthTimeout)
	defer cancel()

	for {
		err := opts.Healthy(ctx, version)
		if err == nil {
			return nil
		}

		select {
		case <-ctx.Done():
			return fmt.Errorf("not healthy within %s: %w", opts.HealthTimeout, err)
		case <-time.After(500 * time.Millisecond):
		}
	}
}

func rollback(ctx context.Context, opts Options, version string, cause error) error {
	fmt.Fprintf(opts.Log, "update to %s failed, restoring %s: %v\n", version, opts.Version, cause)
	return errors.Join(
		fmt.Errorf("update to %s failed and was rolled back: %w", version, cause),
		os.Rename(opts.Binary+".prev", opts.Binary),
		recordFailed(opts.StateDir, version),
		opts.Restart(context.WithoutCancel(ctx)),
	)
}

func recordFailed(stateDir, version string) error {
	data, err := json.Marshal(map[string]string{"failedUpdate": version})
	if err != nil {
		return err
	}

	if err := os.MkdirAll(stateDir, 0o755); err != nil {
		return err
	}
	dir, err := os.OpenRoot(stateDir)
	if err != nil {
		return err
	}
	defer dir.Close()

	tmp := stateFile + ".tmp"
	if err := dir.Remove(tmp); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	f, err := dir.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644)
	if err != nil {
		return err
	}
	_, writeErr := f.Write(data)
	if err := errors.Join(writeErr, f.Chmod(0o644), f.Close()); err != nil {
		return err
	}
	return dir.Rename(tmp, stateFile)
}

func clearFailed(stateDir string) error {
	err := os.Remove(filepath.Join(stateDir, stateFile))
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	return err
}

func parseVersion(v string) ([3]int, error) {
	parts := strings.Split(v, ".")
	if len(parts) != 3 {
		return [3]int{}, fmt.Errorf("version %q is not major.minor.patch", v)
	}

	var out [3]int
	for i, part := range parts {
		n, err := strconv.Atoi(part)
		if err != nil || n < 0 {
			return [3]int{}, fmt.Errorf("version %q is not major.minor.patch", v)
		}
		out[i] = n
	}
	return out, nil
}
