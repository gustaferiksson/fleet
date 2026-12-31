//go:build !linux

package systemd

import "github.com/gustaferiksson/fleet/internal/agent"

func networks() []agent.Network { return nil }
