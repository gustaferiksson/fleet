//go:build darwin

package launchd

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"log"
	"maps"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/gustaferiksson/fleet/internal/agent"
)

const launchctlNotFound = 113

type Host struct {
	dir     string
	include []string
	exclude []string

	awakeMu sync.Mutex
	awake   *exec.Cmd

	statusTraffic   agent.TrafficMeter
	recordedTraffic agent.TrafficMeter
}

func New(include, exclude []string) *Host {
	return &Host{dir: "/Library/LaunchDaemons", include: include, exclude: exclude}
}

type job struct {
	loaded   bool
	pid      int
	runs     int
	exitCode int
	signal   int
	program  string
	stdout   string
	stderr   string
}

func (h *Host) Services(ctx context.Context) ([]agent.Service, error) {
	labels, err := h.labels(ctx)
	if err != nil {
		return nil, err
	}

	domain, err := output(ctx, "/bin/launchctl", "print", "system")
	if err != nil {
		return nil, err
	}

	services := []agent.Service{}
	pids := []int{}
	for _, label := range labels {
		j, err := printJob(ctx, label)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", label, err)
		}
		services = append(services, j.service(label, "services"))
		pids = append(pids, j.pid)
	}

	system := appleJobs(domain)
	for _, label := range slices.Sorted(maps.Keys(system)) {
		if slices.Contains(labels, label) || slices.Contains(h.exclude, label) {
			continue
		}
		services = append(services, system[label].service(label, "system"))
		pids = append(pids, system[label].pid)
	}

	starts := processStarts(ctx, pids)
	for i := range services {
		services[i].Since = starts[pids[i]]
	}
	return services, nil
}

func appleJobs(domain string) map[string]job {
	_, list, _ := strings.Cut(domain, "\n\tservices = {\n")
	list, _, _ = strings.Cut(list, "\n\t}")

	jobs := map[string]job{}
	for line := range strings.Lines(list) {
		fields := strings.Fields(line)
		if len(fields) != 3 || !strings.HasPrefix(fields[2], "com.apple.") {
			continue
		}

		j := job{loaded: true}
		j.pid, _ = strconv.Atoi(fields[0])
		status, _ := strconv.Atoi(fields[1])
		if status < 0 {
			j.signal = -status
		} else {
			j.exitCode = status
		}
		jobs[fields[2]] = j
	}
	return jobs
}

func (h *Host) labels(ctx context.Context) ([]string, error) {
	paths, err := filepath.Glob(filepath.Join(h.dir, "*.plist"))
	if err != nil {
		return nil, err
	}

	labels := slices.Clone(h.include)
	for _, path := range paths {
		label, err := plistLabel(ctx, path)
		if err != nil {
			log.Printf("skipping %s: %v", path, err)
			continue
		}
		if !strings.HasPrefix(label, "dev.gustaf.fleet.") {
			labels = append(labels, label)
		}
	}

	slices.Sort(labels)
	return slices.DeleteFunc(slices.Compact(labels), func(label string) bool { return slices.Contains(h.exclude, label) }), nil
}

func plistLabel(ctx context.Context, path string) (string, error) {
	out, err := output(ctx, "/usr/bin/plutil", "-extract", "Label", "raw", "-o", "-", path)
	if err != nil {
		return "", err
	}

	label := strings.TrimSpace(out)
	if label == "" {
		return "", errors.New("empty Label")
	}
	return label, nil
}

func printJob(ctx context.Context, label string) (job, error) {
	out, err := exec.CommandContext(ctx, "/bin/launchctl", "print", "system/"+label).Output()
	var exit *exec.ExitError
	if errors.As(err, &exit) && exit.ExitCode() == launchctlNotFound {
		return job{}, nil
	}
	if err != nil {
		return job{}, fmt.Errorf("launchctl print: %w", err)
	}
	return parsePrint(string(out)), nil
}

func parsePrint(out string) job {
	j := job{loaded: true}
	for line := range strings.Lines(out) {
		if !strings.HasPrefix(line, "\t") || strings.HasPrefix(line, "\t\t") {
			continue
		}

		key, value, ok := strings.Cut(strings.TrimSpace(line), " = ")
		if !ok {
			continue
		}

		if key == "pid" {
			j.pid, _ = strconv.Atoi(value)
		}
		if key == "runs" {
			j.runs, _ = strconv.Atoi(value)
		}
		if key == "last exit code" {
			code, _, _ := strings.Cut(value, ":")
			j.exitCode, _ = strconv.Atoi(code)
		}
		if key == "last terminating signal" {
			_, signal, _ := strings.Cut(value, ": ")
			j.signal, _ = strconv.Atoi(signal)
		}
		if key == "program" {
			j.program = value
		}
		if key == "stdout path" {
			j.stdout = value
		}
		if key == "stderr path" {
			j.stderr = value
		}
	}
	return j
}

func (j job) service(label, group string) agent.Service {
	return agent.Service{ID: label, Kind: "launchd", Group: group, State: j.state(), Restarts: max(j.runs-1, 0)}
}

func (j job) state() string {
	if j.pid > 0 {
		return "running"
	}

	stoppedBySignal := j.signal == int(syscall.SIGTERM) || j.signal == int(syscall.SIGKILL)
	if j.exitCode != 0 || (j.signal != 0 && !stoppedBySignal) {
		return "failed"
	}
	return "stopped"
}

func processStarts(ctx context.Context, pids []int) map[int]time.Time {
	running := []string{}
	for _, pid := range pids {
		if pid > 0 {
			running = append(running, strconv.Itoa(pid))
		}
	}

	starts := map[int]time.Time{}
	if len(running) == 0 {
		return starts
	}

	cmd := exec.CommandContext(ctx, "/bin/ps", "-o", "pid=,lstart=", "-p", strings.Join(running, ","))
	cmd.Env = []string{"LC_ALL=C"}
	out, _ := cmd.Output() // exits 1 when a pid has gone, still listing the others

	for line := range strings.Lines(string(out)) {
		pid, lstart, _ := strings.Cut(strings.TrimSpace(line), " ")
		n, err := strconv.Atoi(pid)
		if err != nil {
			continue
		}

		started, err := time.ParseInLocation(time.ANSIC, strings.TrimSpace(lstart), time.Local)
		if err == nil {
			starts[n] = started.UTC()
		}
	}
	return starts
}

func (h *Host) Restart(ctx context.Context, service string) error {
	_, err := output(ctx, "/bin/launchctl", "kickstart", "-k", "system/"+service)
	return err
}

func (h *Host) Reboot(ctx context.Context) error {
	_, err := output(ctx, "/sbin/shutdown", "-r", "now")
	return err
}

func (h *Host) ShuttingDown(context.Context) (bool, error) {
	return false, nil
}

func output(ctx context.Context, name string, args ...string) (string, error) {
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Env = []string{"LC_ALL=C"}
	out, err := cmd.Output()

	var exit *exec.ExitError
	if errors.As(err, &exit) {
		return "", fmt.Errorf("%s: %w: %s", filepath.Base(name), err, bytes.TrimSpace(exit.Stderr))
	}
	return string(out), err
}
