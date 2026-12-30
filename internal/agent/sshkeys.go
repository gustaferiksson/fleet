package agent

import (
	"os"
	"path/filepath"
	"strings"
)

func SSHHostKeys() []string {
	paths, _ := filepath.Glob("/etc/ssh/ssh_host_*_key.pub")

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
