package systemd

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"github.com/coreos/go-systemd/v22/dbus"
	godbus "github.com/godbus/dbus/v5"

	"github.com/gustaferiksson/fleet/internal/agent"
)

type fakeBus struct {
	units []dbus.UnitStatus
	files []dbus.UnitFile
	props map[string]map[string]any
	calls int
}

func (b *fakeBus) ListUnitsByPatternsContext(context.Context, []string, []string) ([]dbus.UnitStatus, error) {
	b.calls++
	return b.units, nil
}

func (b *fakeBus) ListUnitFilesByPatternsContext(context.Context, []string, []string) ([]dbus.UnitFile, error) {
	b.calls++
	return b.files, nil
}

func (b *fakeBus) GetUnitPropertiesContext(_ context.Context, unit string) (map[string]any, error) {
	b.calls++
	return b.props[unit], nil
}

func (b *fakeBus) GetServicePropertyContext(_ context.Context, service, name string) (*dbus.Property, error) {
	b.calls++
	return &dbus.Property{Name: name, Value: godbus.MakeVariant(b.props[service][name])}, nil
}

func (b *fakeBus) unit(name, active, fragment, source string, restarts uint32) {
	b.units = append(b.units, dbus.UnitStatus{Name: name, LoadState: "loaded", ActiveState: active})
	b.props[name] = map[string]any{
		"LoadState": "loaded", "ActiveState": active, "FragmentPath": fragment, "SourcePath": source,
		"StateChangeTimestamp": uint64(1_800_000_000_000_000), "NRestarts": restarts, "ExecMainStatus": int32(1),
	}
}

func TestServicesDiscoversAndGroups(t *testing.T) {
	root := t.TempDir()
	h := &Host{exclude: []string{"noisy.service"}, unitDir: filepath.Join(root, "etc/systemd/system") + "/", quadletDir: filepath.Join(root, "etc/containers/systemd") + "/"}
	os.MkdirAll(h.unitDir, 0o755)
	os.MkdirAll(h.quadletDir, 0o755)
	os.WriteFile(h.unitDir+"backup.service", nil, 0o644)
	os.WriteFile(h.unitDir+"idle.service", nil, 0o644)
	os.Symlink(h.unitDir+"backup.service", h.unitDir+"linked.service")
	os.WriteFile(h.quadletDir+"glance.container", []byte("[Container]\nImage=docker.io/glanceapp/glance:latest\nPod=media.pod\n"), 0o644)
	os.WriteFile(h.quadletDir+"media.pod", []byte("[Pod]\n"), 0o644)

	bus := &fakeBus{props: map[string]map[string]any{}}
	bus.unit("glance.service", "active", "/run/systemd/generator/glance.service", h.quadletDir+"glance.container", 0)
	bus.unit("media-pod.service", "active", "/run/systemd/generator/media-pod.service", h.quadletDir+"media.pod", 0)
	bus.unit("parked.service", "inactive", "/run/systemd/generator/parked.service", h.quadletDir+"parked.container", 0)
	bus.unit("backup.service", "failed", h.unitDir+"backup.service", "", 3)
	bus.unit("halted.service", "failed", "/run/systemd/generator/halted.service", h.quadletDir+"halted.container", 0)
	bus.props["halted.service"]["ExecMainStatus"] = int32(143)
	bus.unit("idle.service", "inactive", h.unitDir+"idle.service", "", 0)
	bus.unit("linked.service", "active", h.unitDir+"linked.service", "", 0)
	bus.unit("sshd.service", "active", "/usr/lib/systemd/system/sshd.service", "", 0)
	bus.unit("noisy.service", "active", h.unitDir+"noisy.service", "", 0)
	bus.unit("run-u12.service", "inactive", "", "", 0)
	bus.units = append(bus.units, dbus.UnitStatus{Name: "ghost.service", LoadState: "not-found", ActiveState: "inactive"})
	for i := range 200 {
		bus.unit(fmt.Sprintf("static-%d.service", i), "inactive", "/usr/lib/systemd/system/static.service", "", 0)
	}
	bus.files = []dbus.UnitFile{
		{Path: "/run/systemd/generator/parked.service", Type: "generated"},
		{Path: h.unitDir + "idle.service", Type: "enabled"},
		{Path: "/usr/lib/systemd/system/getty@.service", Type: "enabled"},
	}

	got, err := h.services(t.Context(), bus)
	if err != nil {
		t.Fatal(err)
	}

	since := time.UnixMicro(1_800_000_000_000_000).UTC()
	want := []agent.Service{
		{ID: "backup.service", Kind: "systemd", Group: "services", State: "failed", Since: since, Restarts: 3},
		{ID: "glance.service", Kind: "quadlet", Group: "containers", Pod: "media", State: "running", Since: since, Image: "docker.io/glanceapp/glance:latest"},
		{ID: "halted.service", Kind: "quadlet", Group: "containers", State: "stopped", Since: since},
		{ID: "idle.service", Kind: "systemd", Group: "services", State: "stopped", Since: since},
		{ID: "linked.service", Kind: "systemd", Group: "system", State: "running", Since: since},
		{ID: "media-pod.service", Kind: "quadlet", Group: "containers", Pod: "media", State: "running", Since: since},
		{ID: "parked.service", Kind: "quadlet", Group: "containers", State: "stopped", Since: since},
		{ID: "sshd.service", Kind: "systemd", Group: "system", State: "running", Since: since},
	}
	if !slices.Equal(got, want) {
		t.Errorf("services:\n got %+v\nwant %+v", got, want)
	}

	if wantCalls := 2 + 2*len(want) + 2; bus.calls != wantCalls {
		t.Errorf("%d D-Bus calls for %d loaded units, want %d", bus.calls, len(bus.units), wantCalls)
	}
}
