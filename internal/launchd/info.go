//go:build darwin

package launchd

import (
	"cmp"
	"context"
	"fmt"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/gustaferiksson/fleet/internal/agent"
)

const dataVolume = "/System/Volumes/Data"

var (
	batteryLine   = regexp.MustCompile(`InternalBattery.*\t(\d+)%; ([^;]+);.*present: true`)
	batteryStates = map[string]string{"charging": "charging", "finishing charge": "charging", "charged": "full", "discharging": "discharging"}
)

func (h *Host) Info(ctx context.Context) (agent.HostInfo, error) {
	version, err := output(ctx, "/usr/bin/sw_vers", "-productVersion")
	if err != nil {
		return agent.HostInfo{}, err
	}

	sysctl, err := output(ctx, "/usr/sbin/sysctl", "-n", "kern.bootsessionuuid", "kern.boottime", "vm.loadavg", "hw.model")
	if err != nil {
		return agent.HostInfo{}, err
	}

	info, err := parseInfo(sysctl)
	if err != nil {
		return agent.HostInfo{}, err
	}

	metrics, err := h.Metrics(ctx)
	if err != nil {
		return agent.HostInfo{}, err
	}

	info.OS = "macOS " + strings.TrimSpace(version)
	info.Metrics = metrics
	info.Tags = agent.TailscaleTags(ctx)
	info.SSHHostKeys = agent.SSHHostKeys()
	info.Networks = networks(ctx)

	pmset, _ := output(ctx, "/usr/bin/pmset", "-g", "batt")
	info.Battery = parseBattery(pmset)
	return info, nil
}

func parseBattery(pmset string) *agent.Battery {
	found := batteryLine.FindStringSubmatch(pmset)
	if found == nil {
		return nil
	}

	percent, err := strconv.Atoi(found[1])
	if err != nil {
		return nil
	}
	return &agent.Battery{Percent: percent, State: cmp.Or(batteryStates[found[2]], "idle")}
}

func (h *Host) Metrics(ctx context.Context) (agent.Metrics, error) {
	memsize, err := output(ctx, "/usr/sbin/sysctl", "-n", "hw.memsize")
	if err != nil {
		return agent.Metrics{}, err
	}
	memTotal, err := strconv.ParseUint(strings.TrimSpace(memsize), 10, 64)
	if err != nil {
		return agent.Metrics{}, fmt.Errorf("hw.memsize: %w", err)
	}

	vmStat, err := output(ctx, "/usr/bin/vm_stat")
	if err != nil {
		return agent.Metrics{}, err
	}
	memUsed, err := usedMemory(vmStat)
	if err != nil {
		return agent.Metrics{}, err
	}

	iostat, err := output(ctx, "/usr/sbin/iostat", "-n", "0", "-c", "2", "-w", "1")
	if err != nil {
		return agent.Metrics{}, err
	}
	cpu, err := cpuBusy(iostat)
	if err != nil {
		return agent.Metrics{}, err
	}

	var fs syscall.Statfs_t
	if err := syscall.Statfs(dataVolume, &fs); err != nil {
		return agent.Metrics{}, fmt.Errorf("statfs %s: %w", dataVolume, err)
	}

	return agent.Metrics{
		CPU:    agent.CPU{Percent: cpu, Cores: runtime.NumCPU(), Temperature: processorTemperature()},
		Memory: agent.Usage{UsedBytes: memUsed, TotalBytes: memTotal},
		Disk: agent.Disk{Path: dataVolume, Usage: agent.Usage{
			UsedBytes:  (fs.Blocks - fs.Bfree) * uint64(fs.Bsize),
			TotalBytes: fs.Blocks * uint64(fs.Bsize),
		}},
	}, nil
}

func parseInfo(sysctl string) (agent.HostInfo, error) {
	values := strings.Split(strings.TrimSpace(sysctl), "\n")
	if len(values) != 4 {
		return agent.HostInfo{}, fmt.Errorf("sysctl: want 4 values, got %d", len(values))
	}

	var bootSeconds int64
	if _, err := fmt.Sscanf(values[1], "{ sec = %d,", &bootSeconds); err != nil {
		return agent.HostInfo{}, fmt.Errorf("kern.boottime %q: %w", values[1], err)
	}

	loads := strings.Fields(strings.Trim(values[2], "{ }"))
	if len(loads) == 0 {
		return agent.HostInfo{}, fmt.Errorf("vm.loadavg %q: empty", values[2])
	}
	load1, err := strconv.ParseFloat(loads[0], 64)
	if err != nil {
		return agent.HostInfo{}, fmt.Errorf("vm.loadavg: %w", err)
	}

	return agent.HostInfo{
		Model:    strings.TrimSpace(values[3]),
		BootID:   strings.TrimSpace(values[0]),
		BootTime: time.Unix(bootSeconds, 0).UTC(),
		Load1:    load1,
	}, nil
}

func cpuBusy(iostat string) (float64, error) {
	lines := strings.Split(strings.TrimSpace(iostat), "\n")
	fields := strings.Fields(lines[len(lines)-1])
	if len(lines) < 4 || len(fields) < 3 {
		return 0, fmt.Errorf("iostat: unexpected output %q", iostat)
	}

	idle, err := strconv.ParseFloat(fields[2], 64)
	if err != nil {
		return 0, fmt.Errorf("iostat idle: %w", err)
	}
	return 100 - idle, nil
}

func usedMemory(vmStat string) (uint64, error) {
	var pageSize uint64
	if _, err := fmt.Sscanf(vmStat, "Mach Virtual Memory Statistics: (page size of %d bytes)", &pageSize); err != nil {
		return 0, fmt.Errorf("vm_stat page size: %w", err)
	}

	pages := map[string]uint64{}
	for line := range strings.Lines(vmStat) {
		name, value, ok := strings.Cut(line, ":")
		count, err := strconv.ParseUint(strings.TrimSuffix(strings.TrimSpace(value), "."), 10, 64)
		if ok && err == nil {
			pages[name] = count
		}
	}

	used := pages["Pages active"] + pages["Pages wired down"] + pages["Pages occupied by compressor"]
	if used == 0 {
		return 0, fmt.Errorf("vm_stat: no page counts")
	}
	return used * pageSize, nil
}
