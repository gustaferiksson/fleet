//go:build darwin

package launchd

import (
	"context"
	"net"
	"net/netip"
	"slices"
	"strings"

	"github.com/gustaferiksson/fleet/internal/agent"
)

func networks(ctx context.Context) []agent.Network {
	interfaces, err := net.Interfaces()
	if err != nil {
		return nil
	}

	settings, _ := output(ctx, "/usr/bin/pmset", "-g")
	wakes := slices.ContainsFunc(strings.Split(settings, "\n"), func(line string) bool {
		return slices.Equal(strings.Fields(line), []string{"womp", "1"})
	})

	var found []agent.Network
	for _, card := range interfaces {
		// macOS names Ethernet and Wi-Fi interfaces en, and bridges and VPNs something else.
		if !strings.HasPrefix(card.Name, "en") {
			continue
		}

		addresses, _ := card.Addrs()
		for _, address := range addresses {
			prefix, err := netip.ParsePrefix(address.String())
			if err == nil && prefix.Addr().Is4() {
				found = append(found, agent.Network{MAC: card.HardwareAddr.String(), Address: prefix, Wakes: wakes})
				break
			}
		}
	}
	return found
}
