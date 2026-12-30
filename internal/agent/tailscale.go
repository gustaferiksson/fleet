package agent

import (
	"context"
	"encoding/json"
	"net"
	"net/http"
	"runtime"
	"time"
)

var tailscaled = &http.Client{Transport: &http.Transport{
	DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		socket := "/var/run/tailscale/tailscaled.sock"
		if runtime.GOOS == "darwin" {
			socket = "/var/run/tailscaled.socket"
		}
		return new(net.Dialer).DialContext(ctx, "unix", socket)
	},
}}

func TailscaleTags(ctx context.Context) []string {
	ctx, cancel := context.WithTimeout(ctx, time.Second)
	defer cancel()

	request, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://local-tailscaled.sock/localapi/v0/status?peers=false", nil)
	if err != nil {
		return nil
	}
	response, err := tailscaled.Do(request)
	if err != nil {
		return nil
	}
	defer response.Body.Close()

	var status struct {
		Self struct{ Tags []string }
	}
	if response.StatusCode != http.StatusOK || json.NewDecoder(response.Body).Decode(&status) != nil {
		return nil
	}
	return status.Self.Tags
}
