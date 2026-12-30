package agent

import (
	"net"
	"os"
	"path/filepath"
	"strings"
	"time"
)

func SSHHostKeys() []string {
	paths, _ := filepath.Glob("/etc/ssh/ssh_host_*_key.pub")
	if len(paths) == 0 {
		// macOS makes the keys at the first connection after Remote Login is turned on.
		if connection, err := net.DialTimeout("tcp", "127.0.0.1:22", time.Second); err == nil {
			connection.Close()
		}
	}

	hostKeys := []string{}
	for _, path := range paths {
		data, err := os.ReadFile(path)
		if err != nil {
			continue
		}
		// The third field is a comment with the host's local name.
		if fields := strings.Fields(string(data)); len(fields) >= 2 {
			hostKeys = append(hostKeys, fields[0]+" "+fields[1])
		}
	}
	return hostKeys
}
