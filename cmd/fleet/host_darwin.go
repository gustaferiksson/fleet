package main

import (
	"github.com/gustaferiksson/fleet/internal/agent"
	"github.com/gustaferiksson/fleet/internal/launchd"
)

func newHost(cfg agent.Config) agent.Host {
	return launchd.New(cfg.Include, cfg.Exclude)
}
