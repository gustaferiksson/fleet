//go:build darwin

package launchd

import (
	"context"
	"os"
	"os/exec"
	"strconv"
)

const caffeinate = "/usr/bin/caffeinate"

func (h *Host) KeepAwake(ctx context.Context, seconds int) error {
	h.awakeMu.Lock()
	defer h.awakeMu.Unlock()

	// -u turns a wake over the network into a full one.
	if _, err := output(ctx, caffeinate, "-u", "-t", "1"); err != nil {
		return err
	}

	awake := exec.Command(caffeinate, "-i", "-s", "-t", strconv.Itoa(seconds), "-w", strconv.Itoa(os.Getpid()))
	if err := awake.Start(); err != nil {
		return err
	}
	go awake.Wait()

	if h.awake != nil {
		h.awake.Process.Kill()
	}
	h.awake = awake
	return nil
}
