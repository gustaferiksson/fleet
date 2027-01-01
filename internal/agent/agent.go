package agent

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"iter"
	"net/netip"
	"os"
	"time"

	"github.com/gustaferiksson/fleet/internal/watch"
)

type Host interface {
	Info(ctx context.Context) (HostInfo, error)
	Metrics(ctx context.Context) (Metrics, error)
	Services(ctx context.Context) ([]Service, error)
	WatchServices(ctx context.Context) iter.Seq2[[]Service, error]
	Logs(ctx context.Context, service string, lines int, follow bool) iter.Seq2[LogLine, error]
	Restart(ctx context.Context, service string) error
	Reboot(ctx context.Context) error
	ShuttingDown(ctx context.Context) (bool, error)
}

type HostInfo struct {
	OS       string    `json:"os"`
	Model    string    `json:"model,omitempty"`
	Tags     []string  `json:"tags,omitempty"`
	BootID   string    `json:"bootId"`
	BootTime time.Time `json:"bootTime"`
	Load1    float64   `json:"load1"`

	SSHHostKeys []string  `json:"sshHostKeys"`
	Networks    []Network `json:"networks,omitempty"`
	Metrics
	Battery *Battery `json:"battery,omitempty"`
}

type Battery struct {
	Percent int    `json:"percent"`
	State   string `json:"state"`
}

type Network struct {
	MAC     string       `json:"mac"`
	Address netip.Prefix `json:"address"`
	Wakes   bool         `json:"wakes"`
}

type Metrics struct {
	CPU     CPU      `json:"cpu"`
	Memory  Usage    `json:"memory"`
	Disk    Disk     `json:"disk"`
	Traffic *Traffic `json:"traffic,omitempty"`
}

type CPU struct {
	Percent     float64  `json:"percent"`
	Cores       int      `json:"cores"`
	Temperature *float64 `json:"temperature,omitempty"`
}

type Usage struct {
	UsedBytes  uint64 `json:"usedBytes"`
	TotalBytes uint64 `json:"totalBytes"`
}

type Disk struct {
	Path string `json:"path"`
	Usage
}

type Service struct {
	ID       string    `json:"id"`
	Kind     string    `json:"kind"`
	Group    string    `json:"group"`
	Pod      string    `json:"pod,omitempty"`
	State    string    `json:"state"`
	Since    time.Time `json:"since,omitzero"`
	Restarts int       `json:"restarts"`
	Image    string    `json:"image,omitempty"`
}

type Status struct {
	Name    string `json:"name"`
	Version string `json:"version"`
	HostInfo
	KeysetVersion int       `json:"keysetVersion"`
	NeedsApproval *bool     `json:"needsApproval,omitempty"`
	FailedUpdate  string    `json:"failedUpdate,omitempty"`
	Services      []Service `json:"services"`
}

type Event struct {
	Event   string    `json:"event"`
	Time    time.Time `json:"time"`
	Status  *Status   `json:"status,omitempty"`
	Service *Service  `json:"service,omitempty"`
}

type LogLine struct {
	Time     time.Time `json:"time"`
	Priority int       `json:"priority"`
	Message  string    `json:"message"`
}

type Config struct {
	Name      string        `json:"name"`
	Listen    string        `json:"listen"`
	Include   []string      `json:"include"`
	Exclude   []string      `json:"exclude"`
	Approvals bool          `json:"approvals,omitempty"`
	Watch     *watch.Config `json:"watch,omitempty"`
}

func LoadConfig(path string) (Config, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return Config{}, err
	}

	var cfg Config
	if err := json.Unmarshal(data, &cfg); err != nil {
		return Config{}, fmt.Errorf("%s: %w", path, err)
	}

	if cfg.Listen == "" {
		return Config{}, errors.New(path + ": listen is required")
	}

	if cfg.Name == "" {
		hostname, err := os.Hostname()
		if err != nil {
			return Config{}, err
		}
		cfg.Name = hostname
	}
	return cfg, nil
}
