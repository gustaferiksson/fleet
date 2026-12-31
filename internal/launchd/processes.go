//go:build darwin

package launchd

// #include <libproc.h>
// #include <sys/sysctl.h>
//
// static int readProcess(int pid, struct kinfo_proc *info, time_t *start) {
// 	int name[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
// 	size_t size = sizeof *info;
// 	if (sysctl(name, 4, info, &size, NULL, 0) != 0 || size == 0) return 0;
// 	*start = info->kp_proc.p_starttime.tv_sec;
// 	return info->kp_proc.p_stat != SZOMB;
// }
import "C"

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"time"
	"unsafe"

	"github.com/gustaferiksson/fleet/internal/agent"
	"github.com/gustaferiksson/fleet/internal/apps"
	"github.com/gustaferiksson/fleet/internal/desktop"
)

var memoryUnits = map[rune]float64{'B': 1, 'K': 1 << 10, 'M': 1 << 20, 'G': 1 << 30, 'T': 1 << 40}

func (h *Host) Processes(ctx context.Context) (agent.Processes, error) {
	top, err := output(ctx, "/usr/bin/top", "-l", "2", "-s", "1", "-stats", "pid,cpu,mem")
	if err != nil {
		return agent.Processes{}, err
	}

	processes := []agent.Process{}
	_, latest, _ := strings.CutLast(top, "\nPID")
	for line := range strings.Lines(latest) {
		var pid int
		var cpu, memory float64
		var unit rune
		if _, err := fmt.Sscanf(line, "%d %g %g%c", &pid, &cpu, &memory, &unit); err != nil {
			continue
		}
		process, err := h.Process(pid)
		if err != nil {
			continue
		}
		process.CPU, process.MemoryBytes = cpu/float64(runtime.NumCPU()), uint64(memory*memoryUnits[unit])
		processes = append(processes, process)
	}
	if len(processes) == 0 {
		return agent.Processes{}, fmt.Errorf("top: unexpected output %.200q", top)
	}

	running, err := apps.List(ctx)
	if errors.Is(err, desktop.ErrLoggedOut) {
		return agent.Processes{Processes: processes}, nil
	}
	if err != nil {
		log.Printf("listing apps: %v", err)
		return agent.Processes{Processes: processes}, nil
	}
	return agent.Processes{Processes: processes, Apps: withHelpers(running, processes)}, nil
}

func withHelpers(running []apps.App, processes []agent.Process) []agent.Process {
	isApp := map[int]bool{}
	for _, app := range running {
		isApp[app.PID] = true
	}

	list := []agent.Process{}
	for _, app := range running {
		i := slices.IndexFunc(processes, func(p agent.Process) bool { return p.PID == app.PID })
		if i < 0 {
			continue
		}

		total := processes[i]
		total.Name, total.BundleID = cmp.Or(app.Name, total.Name), app.BundleID
		bundle, _, isBundled := strings.CutLast(total.Path, ".app/")
		for _, process := range processes {
			if isBundled && !isApp[process.PID] && strings.HasPrefix(process.Path, bundle+".app/") {
				total.CPU += process.CPU
				total.MemoryBytes += process.MemoryBytes
			}
		}
		list = append(list, total)
	}
	return list
}

func (h *Host) Quit(ctx context.Context, process agent.Process, force bool) error {
	signal := syscall.SIGKILL
	if !force {
		signal = syscall.SIGTERM
		isApp, err := apps.Quit(ctx, process.PID, process.Start)
		if isApp || (err != nil && !errors.Is(err, desktop.ErrLoggedOut)) {
			return err
		}
	}

	current, err := h.Process(process.PID)
	if err != nil || !current.Start.Equal(process.Start) {
		return nil
	}
	return syscall.Kill(process.PID, signal)
}

func (h *Host) Process(pid int) (agent.Process, error) {
	var info C.struct_kinfo_proc
	var start C.time_t
	if C.readProcess(C.int(pid), &info, &start) == 0 {
		return agent.Process{}, fmt.Errorf("process %d: %w", pid, os.ErrNotExist)
	}

	process := agent.Process{
		PID:   pid,
		Start: time.Unix(int64(start), 0).UTC(),
		Name:  C.GoString(&info.kp_proc.p_comm[0]),
		UID:   int(info.kp_eproc.e_ucred.cr_uid),
	}

	path := make([]byte, C.PROC_PIDPATHINFO_MAXSIZE)
	if length := C.proc_pidpath(C.int(pid), unsafe.Pointer(&path[0]), C.uint32_t(len(path))); length > 0 {
		process.Path = string(path[:length])
		process.Name = filepath.Base(process.Path)
	}
	return process, nil
}
