package systemd

import (
	"context"
	"fmt"

	"github.com/coreos/go-systemd/v22/dbus"
	godbus "github.com/godbus/dbus/v5"
)

func (h *Host) Restart(ctx context.Context, service string) error {
	conn, err := dbus.NewSystemConnectionContext(ctx)
	if err != nil {
		return fmt.Errorf("connecting to systemd: %w", err)
	}
	defer conn.Close()

	done := make(chan string, 1)
	if _, err := conn.RestartUnitContext(ctx, service, "replace", done); err != nil {
		return err
	}

	select {
	case result := <-done:
		if result != "done" {
			return fmt.Errorf("restarting %s: job %s", service, result)
		}
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (h *Host) Reboot(ctx context.Context) error {
	conn, err := godbus.ConnectSystemBus(godbus.WithContext(ctx))
	if err != nil {
		return fmt.Errorf("connecting to the system bus: %w", err)
	}
	defer conn.Close()

	logind := conn.Object("org.freedesktop.login1", "/org/freedesktop/login1")
	return logind.CallWithContext(ctx, "org.freedesktop.login1.Manager.Reboot", 0, false).Err
}

func (h *Host) ShuttingDown(ctx context.Context) (bool, error) {
	conn, err := godbus.ConnectSystemBus(godbus.WithContext(ctx))
	if err != nil {
		return false, fmt.Errorf("connecting to the system bus: %w", err)
	}
	defer conn.Close()

	var state godbus.Variant
	systemd := conn.Object("org.freedesktop.systemd1", "/org/freedesktop/systemd1")
	if err := systemd.CallWithContext(ctx, "org.freedesktop.DBus.Properties.Get", 0, "org.freedesktop.systemd1.Manager", "SystemState").Store(&state); err != nil {
		return false, err
	}
	return state.Value() == "stopping", nil
}
