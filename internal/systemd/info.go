package systemd

import (
	"cmp"
	"context"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/gustaferiksson/fleet/internal/agent"
)

var batteryStates = map[string]string{"Charging": "charging", "Discharging": "discharging", "Full": "full"}

func (h *Host) Info(ctx context.Context) (agent.HostInfo, error) {
	osRelease, err := os.ReadFile("/etc/os-release")
	if err != nil {
		return agent.HostInfo{}, err
	}

	bootID, err := os.ReadFile("/proc/sys/kernel/random/boot_id")
	if err != nil {
		return agent.HostInfo{}, err
	}

	bootTime, err := procField("/proc/stat", "btime")
	if err != nil {
		return agent.HostInfo{}, err
	}

	loadavg, err := os.ReadFile("/proc/loadavg")
	if err != nil {
		return agent.HostInfo{}, err
	}
	load1, err := strconv.ParseFloat(strings.Fields(string(loadavg))[0], 64)
	if err != nil {
		return agent.HostInfo{}, fmt.Errorf("/proc/loadavg: %w", err)
	}

	metrics, err := readMetrics(ctx, &h.statusCPU, &h.statusTraffic)
	if err != nil {
		return agent.HostInfo{}, err
	}

	return agent.HostInfo{
		OS:       prettyName(string(osRelease)),
		Model:    hardwareModel(),
		Tags:     agent.TailscaleTags(ctx),
		BootID:   strings.TrimSpace(string(bootID)),
		BootTime: time.Unix(int64(bootTime), 0).UTC(),
		Load1:    load1,
		Metrics:  metrics,

		SSHHostKeys: agent.SSHHostKeys(),
		Networks:    networks(),
		Battery:     readBattery(),
	}, nil
}

func readBattery() *agent.Battery {
	supplies, _ := filepath.Glob("/sys/class/power_supply/*")
	for _, supply := range supplies {
		kind, _ := os.ReadFile(filepath.Join(supply, "type"))
		scope, _ := os.ReadFile(filepath.Join(supply, "scope"))
		if strings.TrimSpace(string(kind)) != "Battery" || strings.TrimSpace(string(scope)) == "Device" {
			continue
		}

		capacity, _ := os.ReadFile(filepath.Join(supply, "capacity"))
		percent, err := strconv.Atoi(strings.TrimSpace(string(capacity)))
		if err != nil {
			continue
		}

		status, _ := os.ReadFile(filepath.Join(supply, "status"))
		return &agent.Battery{Percent: percent, State: cmp.Or(batteryStates[strings.TrimSpace(string(status))], "idle")}
	}
	return nil
}

func (h *Host) Metrics(ctx context.Context) (agent.Metrics, error) {
	return readMetrics(ctx, &h.recordedCPU, &h.recordedTraffic)
}

func readMetrics(ctx context.Context, meter *cpuMeter, traffic *agent.TrafficMeter) (agent.Metrics, error) {
	memTotal, err := procField("/proc/meminfo", "MemTotal:")
	if err != nil {
		return agent.Metrics{}, err
	}
	memAvailable, err := procField("/proc/meminfo", "MemAvailable:")
	if err != nil {
		return agent.Metrics{}, err
	}

	var fs syscall.Statfs_t
	if err := syscall.Statfs("/var", &fs); err != nil {
		return agent.Metrics{}, fmt.Errorf("statfs /var: %w", err)
	}

	cpu, err := meter.busy(ctx)
	if err != nil {
		return agent.Metrics{}, err
	}

	return agent.Metrics{
		CPU:    agent.CPU{Percent: cpu, Cores: runtime.NumCPU(), Temperature: processorTemperature()},
		Memory: agent.Usage{UsedBytes: (memTotal - memAvailable) * 1024, TotalBytes: memTotal * 1024},
		Disk: agent.Disk{Path: "/var", Usage: agent.Usage{
			UsedBytes:  (fs.Blocks - fs.Bfree) * uint64(fs.Bsize),
			TotalBytes: fs.Blocks * uint64(fs.Bsize),
		}},
		Traffic: traffic.Speed(ctx, countTraffic),
	}, nil
}

func countTraffic(context.Context) (agent.Traffic, bool) {
	var total agent.Traffic
	// Only real network cards have a device. What a VPN or a container sends goes through one of them too.
	devices, _ := filepath.Glob("/sys/class/net/*/device")
	for _, device := range devices {
		counters := filepath.Join(filepath.Dir(device), "statistics")
		down, _ := os.ReadFile(filepath.Join(counters, "rx_bytes"))
		up, _ := os.ReadFile(filepath.Join(counters, "tx_bytes"))
		received, downErr := strconv.ParseFloat(strings.TrimSpace(string(down)), 64)
		sent, upErr := strconv.ParseFloat(strings.TrimSpace(string(up)), 64)
		if downErr == nil && upErr == nil {
			total.Down += received
			total.Up += sent
		}
	}
	return total, len(devices) > 0
}

func processorTemperature() *float64 {
	var readings []float64
	sensors, _ := filepath.Glob("/sys/class/hwmon/hwmon*")
	for _, sensor := range sensors {
		name, _ := os.ReadFile(filepath.Join(sensor, "name"))
		// Intel, AMD, and cpu_thermal on a Raspberry Pi.
		if kind := strings.TrimSpace(string(name)); kind != "coretemp" && kind != "k10temp" && !strings.HasPrefix(kind, "cpu") {
			continue
		}

		inputs, _ := filepath.Glob(filepath.Join(sensor, "temp*_input"))
		// The first Ryzen chips add up to 27 °C to temp1 to steer the fan.
		if label, _ := os.ReadFile(filepath.Join(sensor, "temp2_label")); strings.TrimSpace(string(label)) == "Tdie" {
			inputs = []string{filepath.Join(sensor, "temp2_input")}
		}
		for _, input := range inputs {
			reading, _ := os.ReadFile(input)
			if millidegrees, err := strconv.ParseFloat(strings.TrimSpace(string(reading)), 64); err == nil {
				readings = append(readings, millidegrees/1000)
			}
		}
	}
	if len(readings) == 0 {
		return nil
	}
	return new(math.Round(slices.Max(readings)*10) / 10)
}

func hardwareModel() string {
	if model, err := os.ReadFile("/proc/device-tree/model"); err == nil {
		return strings.TrimRight(string(model), "\x00\n")
	}

	field := "product_name"
	// Lenovo keeps its machine type in product_name and the model name in product_version.
	if vendor, _ := os.ReadFile("/sys/class/dmi/id/sys_vendor"); strings.TrimSpace(string(vendor)) == "LENOVO" {
		field = "product_version"
	}
	model, _ := os.ReadFile("/sys/class/dmi/id/" + field)
	return strings.TrimSpace(string(model))
}

type cpuTicks struct {
	busy  uint64
	total uint64
}

type cpuMeter struct {
	mu      sync.Mutex
	last    cpuTicks
	percent float64
}

func (m *cpuMeter) busy(ctx context.Context) (float64, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	previous := m.last
	if previous.total == 0 {
		first, err := readCPUTicks()
		if err != nil {
			return 0, err
		}
		previous = first

		select {
		case <-ctx.Done():
			return 0, ctx.Err()
		case <-time.After(200 * time.Millisecond):
		}
	}

	current, err := readCPUTicks()
	if err != nil {
		return 0, err
	}
	if current.total <= previous.total {
		return m.percent, nil
	}

	m.last = current
	m.percent = 100 * float64(current.busy-previous.busy) / float64(current.total-previous.total)
	return m.percent, nil
}

func readCPUTicks() (cpuTicks, error) {
	data, err := os.ReadFile("/proc/stat")
	if err != nil {
		return cpuTicks{}, err
	}

	line, _, _ := strings.Cut(string(data), "\n")
	fields := strings.Fields(line)
	if len(fields) < 5 || fields[0] != "cpu" {
		return cpuTicks{}, fmt.Errorf("/proc/stat: unexpected cpu line %q", line)
	}

	var ticks cpuTicks
	for i, field := range fields[1:min(len(fields), 9)] {
		n, err := strconv.ParseUint(field, 10, 64)
		if err != nil {
			return cpuTicks{}, fmt.Errorf("/proc/stat: %w", err)
		}
		ticks.total += n
		if i != 3 && i != 4 {
			ticks.busy += n
		}
	}
	return ticks, nil
}

func procField(path, name string) (uint64, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return 0, err
	}

	for line := range strings.Lines(string(data)) {
		fields := strings.Fields(line)
		if len(fields) >= 2 && fields[0] == name {
			return strconv.ParseUint(fields[1], 10, 64)
		}
	}
	return 0, fmt.Errorf("%s: no %s", path, name)
}

func prettyName(osRelease string) string {
	for line := range strings.Lines(osRelease) {
		if value, ok := strings.CutPrefix(strings.TrimSpace(line), "PRETTY_NAME="); ok {
			return strings.Trim(value, `"'`)
		}
	}
	return "Linux"
}
