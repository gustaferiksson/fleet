package main

import (
	"github.com/gustaferiksson/fleet/internal/agent"
	"github.com/gustaferiksson/fleet/internal/systemd"
)

func newHost(cfg agent.Config) agent.Host {
	return systemd.New(cfg.Include, cfg.Exclude)
}
