package systemd

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/gustaferiksson/fleet/internal/agent"
)

const (
	kernelThread   = 0x00200000
	ticksPerSecond = 100
)

type processStat struct {
	name        string
	isKernel    bool
	start       uint64
	busy        uint64
	memoryBytes uint64
}

func (h *Host) Processes(ctx context.Context) (agent.Processes, error) {
	if _, err := os.Stat("/proc/1/stat"); err != nil {
		return agent.Processes{}, agent.ErrProcessesHidden
	}

	bootTime, err := procField("/proc/stat", "btime")
	if err != nil {
		return agent.Processes{}, err
	}

	before, err := readCPUTicks()
	if err != nil {
		return agent.Processes{}, err
	}
	earlier := readProcesses()

	select {
	case <-ctx.Done():
		return agent.Processes{}, ctx.Err()
	case <-time.After(time.Second):
	}

	after, err := readCPUTicks()
	if err != nil {
		return agent.Processes{}, err
	}

	processes := []agent.Process{}
	for pid, stat := range readProcesses() {
		busy := stat.busy
		if previous := earlier[pid]; previous.start == stat.start {
			busy -= previous.busy
		}

		dir := filepath.Join("/proc", strconv.Itoa(pid))
		uid, err := procField(filepath.Join(dir, "status"), "Uid:")
		if err != nil {
			continue
		}
		cgroup, _ := os.ReadFile(filepath.Join(dir, "cgroup"))

		processes = append(processes, agent.Process{
			PID:         pid,
			Start:       time.Unix(int64(bootTime+stat.start/ticksPerSecond), 0).UTC(),
			Name:        stat.name,
			UID:         int(uid),
			CPU:         100 * float64(busy) / float64(max(after.total-before.total, 1)),
			MemoryBytes: stat.memoryBytes,
			Service:     serviceOf(string(cgroup)),
			IsKernel:    stat.isKernel,
		})
	}
	return agent.Processes{Processes: processes}, nil
}

func readProcesses() map[int]processStat {
	processes := map[int]processStat{}
	paths, _ := filepath.Glob("/proc/[0-9]*/stat")
	for _, path := range paths {
		data, err := os.ReadFile(path)
		if err != nil {
			continue
		}
		pid, stat, err := parseStat(string(data))
		if err == nil {
			processes[pid] = stat
		}
	}
	return processes
}

func parseStat(data string) (int, processStat, error) {
	head, rest, _ := strings.CutLast(data, ")")
	id, name, _ := strings.Cut(head, " (")
	pid, err := strconv.Atoi(id)
	fields := strings.Fields(rest)
	if err != nil || len(fields) < 22 {
		return 0, processStat{}, fmt.Errorf("unexpected process %q", data)
	}

	numbers := map[int]uint64{}
	for _, field := range []int{6, 11, 12, 19, 21} {
		n, err := strconv.ParseUint(fields[field], 10, 64)
		if err != nil {
			return 0, processStat{}, fmt.Errorf("process %d: %w", pid, err)
		}
		numbers[field] = n
	}
	return pid, processStat{
		name:        name,
		isKernel:    numbers[6]&kernelThread != 0,
		busy:        numbers[11] + numbers[12],
		start:       numbers[19],
		memoryBytes: numbers[21] * uint64(os.Getpagesize()),
	}, nil
}

func serviceOf(cgroup string) string {
	for part := range strings.FieldsFuncSeq(cgroup, func(r rune) bool { return r == '/' || r == '\n' }) {
		if strings.HasSuffix(part, ".service") {
			return part
		}
	}
	return ""
}
