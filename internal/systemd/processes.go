package systemd

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/gustaferiksson/fleet/internal/agent"
)

const (
	kernelThread   = 0x00200000
	ticksPerSecond = 100
)

type processSample struct {
	agent.Process
	startTicks uint64
	busyTicks  uint64
}

func (h *Host) Processes(ctx context.Context) (agent.Processes, error) {
	before, err := readCPUTicks()
	if err != nil {
		return agent.Processes{}, err
	}
	earlier, err := readProcesses()
	if err != nil {
		return agent.Processes{}, err
	}

	select {
	case <-ctx.Done():
		return agent.Processes{}, ctx.Err()
	case <-time.After(time.Second):
	}

	after, err := readCPUTicks()
	if err != nil {
		return agent.Processes{}, err
	}
	latest, err := readProcesses()
	if err != nil {
		return agent.Processes{}, err
	}

	processes := []agent.Process{}
	for pid, sample := range latest {
		busy := sample.busyTicks
		if previous := earlier[pid]; previous.startTicks == sample.startTicks {
			busy -= previous.busyTicks
		}
		sample.CPU = 100 * float64(busy) / float64(max(after.total-before.total, 1))
		processes = append(processes, sample.Process)
	}
	return agent.Processes{Processes: processes}, nil
}

func (h *Host) Quit(_ context.Context, process agent.Process, force bool) error {
	// This keeps hold of the process itself, so the signal cannot reach another one that gets its pid.
	target, err := os.FindProcess(process.PID)
	if err != nil {
		return err
	}
	defer target.Release()

	current, err := h.Process(process.PID)
	if errors.Is(err, os.ErrNotExist) || (err == nil && !current.Start.Equal(process.Start)) {
		return nil
	}
	if err != nil {
		return err
	}

	signal := syscall.SIGTERM
	if force {
		signal = syscall.SIGKILL
	}
	err = target.Signal(signal)
	if errors.Is(err, syscall.EPERM) {
		return agent.ErrNeedsInstall
	}
	if errors.Is(err, os.ErrProcessDone) {
		return nil
	}
	return err
}

func (h *Host) Process(pid int) (agent.Process, error) {
	bootTime, err := procField("/proc/stat", "btime")
	if err != nil {
		return agent.Process{}, err
	}
	sample, err := readProcess(pid, bootTime)
	return sample.Process, err
}

func readProcesses() (map[int]processSample, error) {
	bootTime, err := procField("/proc/stat", "btime")
	if err != nil {
		return nil, err
	}

	processes := map[int]processSample{}
	dirs, _ := filepath.Glob("/proc/[0-9]*")
	for _, dir := range dirs {
		pid, _ := strconv.Atoi(filepath.Base(dir))
		sample, err := readProcess(pid, bootTime)
		if errors.Is(err, agent.ErrNeedsInstall) {
			return nil, err
		}
		if err == nil {
			processes[pid] = sample
		}
	}
	return processes, nil
}

func readProcess(pid int, bootTime uint64) (processSample, error) {
	// ProtectProc=invisible in a unit from before /processes hides everything that belongs to another user.
	if _, err := os.Stat("/proc/1/stat"); err != nil {
		return processSample{}, agent.ErrNeedsInstall
	}

	dir := filepath.Join("/proc", strconv.Itoa(pid))
	stat, statErr := os.ReadFile(filepath.Join(dir, "stat"))
	cgroup, cgroupErr := os.ReadFile(filepath.Join(dir, "cgroup"))
	uid, uidErr := procField(filepath.Join(dir, "status"), "Uid:")
	if errors.Join(statErr, cgroupErr, uidErr) != nil {
		return processSample{}, os.ErrNotExist
	}

	head, rest, _ := strings.CutLast(string(stat), ")")
	_, name, _ := strings.Cut(head, "(")
	fields := strings.Fields(rest)
	if len(fields) < 22 {
		return processSample{}, fmt.Errorf("process %d: unexpected stat %q", pid, stat)
	}
	if fields[0] == "Z" {
		return processSample{}, os.ErrNotExist
	}

	flags, flagsErr := strconv.ParseUint(fields[6], 10, 64)
	user, userErr := strconv.ParseUint(fields[11], 10, 64)
	system, systemErr := strconv.ParseUint(fields[12], 10, 64)
	start, startErr := strconv.ParseUint(fields[19], 10, 64)
	pages, pagesErr := strconv.ParseUint(fields[21], 10, 64)
	if err := errors.Join(flagsErr, userErr, systemErr, startErr, pagesErr); err != nil {
		return processSample{}, fmt.Errorf("process %d: %w", pid, err)
	}

	return processSample{startTicks: start, busyTicks: user + system, Process: agent.Process{
		PID:         pid,
		Start:       time.Unix(int64(bootTime+start/ticksPerSecond), 0).UTC(),
		Name:        name,
		UID:         int(uid),
		MemoryBytes: pages * uint64(os.Getpagesize()),
		Service:     serviceOf(string(cgroup)),
		IsKernel:    flags&kernelThread != 0,
	}}, nil
}

func serviceOf(cgroup string) string {
	for part := range strings.FieldsFuncSeq(cgroup, func(r rune) bool { return r == '/' || r == '\n' }) {
		if strings.HasSuffix(part, ".service") {
			return part
		}
	}
	return ""
}
