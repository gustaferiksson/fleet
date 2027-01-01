package systemd

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"iter"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/coreos/go-systemd/v22/dbus"

	"github.com/gustaferiksson/fleet/internal/agent"
)

var states = map[string]string{
	"active":       "running",
	"reloading":    "running",
	"refreshing":   "running",
	"activating":   "starting",
	"deactivating": "stopping",
	"inactive":     "stopped",
	"failed":       "failed",
}

type Host struct {
	include    []string
	exclude    []string
	unitDir    string
	quadletDir string

	statusCPU       cpuMeter
	recordedCPU     cpuMeter
	statusTraffic   agent.TrafficMeter
	recordedTraffic agent.TrafficMeter
}

func New(include, exclude []string) *Host {
	return &Host{include: include, exclude: exclude, unitDir: "/etc/systemd/system/", quadletDir: "/etc/containers/systemd/"}
}

type bus interface {
	ListUnitsByPatternsContext(ctx context.Context, states, patterns []string) ([]dbus.UnitStatus, error)
	ListUnitFilesByPatternsContext(ctx context.Context, states, patterns []string) ([]dbus.UnitFile, error)
	GetUnitPropertiesContext(ctx context.Context, unit string) (map[string]any, error)
	GetServicePropertyContext(ctx context.Context, service, propertyName string) (*dbus.Property, error)
}

func (h *Host) Services(ctx context.Context) ([]agent.Service, error) {
	conn, err := dbus.NewSystemConnectionContext(ctx)
	if err != nil {
		return nil, fmt.Errorf("connecting to systemd: %w", err)
	}
	defer conn.Close()

	return h.services(ctx, conn)
}

func (h *Host) services(ctx context.Context, conn bus) ([]agent.Service, error) {
	units, err := conn.ListUnitsByPatternsContext(ctx, nil, []string{"*.service"})
	if err != nil {
		return nil, err
	}

	files, err := conn.ListUnitFilesByPatternsContext(ctx, []string{"enabled", "enabled-runtime", "generated"}, []string{"*.service"})
	if err != nil {
		return nil, err
	}

	enabled := map[string]bool{}
	for _, f := range files {
		enabled[filepath.Base(f.Path)] = true
	}

	candidates := slices.Clone(h.include)
	for _, u := range units {
		if u.LoadState != "not-found" && (u.ActiveState != "inactive" || enabled[u.Name]) {
			candidates = append(candidates, u.Name)
		}
	}

	slices.Sort(candidates)
	services := []agent.Service{}
	for _, name := range slices.Compact(candidates) {
		if slices.Contains(h.exclude, name) {
			continue
		}

		svc, ok, err := h.service(ctx, conn, name)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", name, err)
		}
		if ok {
			services = append(services, svc)
		}
	}
	return services, nil
}

func (h *Host) service(ctx context.Context, conn bus, name string) (agent.Service, bool, error) {
	props, err := conn.GetUnitPropertiesContext(ctx, name)
	if err != nil {
		return agent.Service{}, false, err
	}

	load, _ := props["LoadState"].(string)
	active, _ := props["ActiveState"].(string)
	fragment, _ := props["FragmentPath"].(string)
	source, _ := props["SourcePath"].(string)
	changed, _ := props["StateChangeTimestamp"].(uint64)
	if load == "not-found" {
		return agent.Service{}, false, nil
	}

	nRestarts, err := conn.GetServicePropertyContext(ctx, name, "NRestarts")
	if err != nil {
		return agent.Service{}, false, err
	}
	restarts, _ := nRestarts.Value.Value().(uint32)

	state, ok := states[active]
	if !ok {
		state = "stopped"
	}
	if state == "failed" {
		mainStatus, err := conn.GetServicePropertyContext(ctx, name, "ExecMainStatus")
		if err != nil {
			return agent.Service{}, false, err
		}
		// Containers that die on SIGTERM exit 143, which systemd marks failed after a plain systemctl stop.
		if status, _ := mainStatus.Value.Value().(int32); status == 143 {
			state = "stopped"
		}
	}

	svc := agent.Service{ID: name, Kind: "systemd", Group: "system", State: state, Restarts: int(restarts)}
	if changed > 0 {
		svc.Since = time.UnixMicro(int64(changed)).UTC()
	}
	if h.ownUnitFile(fragment) {
		svc.Group = "services"
	}
	if strings.HasPrefix(source, h.quadletDir) {
		svc.Kind = "quadlet"
		svc.Group = "containers"
		svc.Image, svc.Pod = quadlet(source)
	}
	return svc, true, nil
}

func (h *Host) ownUnitFile(path string) bool {
	if !strings.HasPrefix(path, h.unitDir) {
		return false
	}
	info, err := os.Lstat(path)
	return err == nil && info.Mode().IsRegular()
}

func quadlet(path string) (image, pod string) {
	if name, ok := strings.CutSuffix(filepath.Base(path), ".pod"); ok {
		pod = name
	}

	data, err := os.ReadFile(path)
	if err != nil {
		return image, pod
	}

	for line := range strings.Lines(string(data)) {
		key, value, _ := strings.Cut(strings.TrimSpace(line), "=")
		if key == "Image" {
			image = strings.TrimSpace(value)
		}
		if key == "Pod" {
			pod = strings.TrimSuffix(strings.TrimSpace(value), ".pod")
		}
	}
	return image, pod
}

func (h *Host) Logs(ctx context.Context, service string, lines int, follow bool) iter.Seq2[agent.LogLine, error] {
	return func(yield func(agent.LogLine, error) bool) {
		args := []string{"--output=json", "--no-pager", "--unit=" + service, "--lines=" + strconv.Itoa(lines)}
		if follow {
			args = append(args, "--follow")
		}

		var stderr bytes.Buffer
		cmd := exec.CommandContext(ctx, "journalctl", args...)
		cmd.Stderr = &stderr
		stdout, err := cmd.StdoutPipe()
		if err != nil {
			yield(agent.LogLine{}, err)
			return
		}
		if err := cmd.Start(); err != nil {
			yield(agent.LogLine{}, err)
			return
		}

		scanner := bufio.NewScanner(stdout)
		scanner.Buffer(make([]byte, 64*1024), 1<<20)
		for scanner.Scan() {
			line, err := parseEntry(scanner.Bytes())
			if !yield(line, err) || err != nil {
				cmd.Process.Kill()
				cmd.Wait()
				return
			}
		}

		if err := scanner.Err(); err != nil {
			cmd.Process.Kill()
			cmd.Wait()
			yield(agent.LogLine{}, err)
			return
		}
		if err := cmd.Wait(); err != nil && ctx.Err() == nil {
			yield(agent.LogLine{}, fmt.Errorf("journalctl: %w: %s", err, bytes.TrimSpace(stderr.Bytes())))
		}
	}
}

func parseEntry(data []byte) (agent.LogLine, error) {
	var entry struct {
		Timestamp string          `json:"__REALTIME_TIMESTAMP"`
		Priority  string          `json:"PRIORITY"`
		Message   json.RawMessage `json:"MESSAGE"`
	}
	if err := json.Unmarshal(data, &entry); err != nil {
		return agent.LogLine{}, fmt.Errorf("journal entry: %w", err)
	}

	micros, err := strconv.ParseInt(entry.Timestamp, 10, 64)
	if err != nil {
		return agent.LogLine{}, fmt.Errorf("journal timestamp %q: %w", entry.Timestamp, err)
	}

	priority, err := strconv.Atoi(entry.Priority)
	if err != nil {
		priority = 6
	}

	var message string
	if json.Unmarshal(entry.Message, &message) != nil {
		var raw []byte
		json.Unmarshal(entry.Message, &raw)
		message = strings.ToValidUTF8(string(raw), string(utf8.RuneError))
	}
	return agent.LogLine{Time: time.UnixMicro(micros).UTC(), Priority: priority, Message: message}, nil
}
