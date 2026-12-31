package systemd

import (
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"unsafe"

	"github.com/gustaferiksson/fleet/internal/agent"
)

const ethernet = "1"

func networks() []agent.Network {
	// Only an interface of real hardware has a device, so this leaves out bridges, VPNs and containers.
	devices, _ := filepath.Glob("/sys/class/net/*/device")

	var found []agent.Network
	for _, device := range devices {
		card := filepath.Dir(device)
		kind, _ := os.ReadFile(card + "/type")
		address, ok := interfaceAddress(filepath.Base(card))
		if !ok || strings.TrimSpace(string(kind)) != ethernet {
			continue
		}

		mac, _ := os.ReadFile(card + "/address")
		wakeup, _ := os.ReadFile(device + "/power/wakeup")
		found = append(found, agent.Network{
			MAC:     strings.TrimSpace(string(mac)),
			Address: address,
			Wakes:   strings.TrimSpace(string(wakeup)) == "enabled",
		})
	}
	return found
}

// The unit blocks netlink, which net.Interfaces needs, and /proc/net does not say which interface has which address.
func interfaceAddress(name string) (netip.Prefix, bool) {
	socket, err := syscall.Socket(syscall.AF_INET, syscall.SOCK_DGRAM|syscall.SOCK_CLOEXEC, 0)
	if err != nil {
		return netip.Prefix{}, false
	}
	defer syscall.Close(socket)

	type ifreq struct {
		name    [syscall.IFNAMSIZ]byte
		family  uint16
		port    uint16
		address [4]byte
		_       [16]byte
	}
	var address, mask ifreq
	copy(address.name[:], name)
	copy(mask.name[:], name)

	_, _, addressErr := syscall.Syscall(syscall.SYS_IOCTL, uintptr(socket), syscall.SIOCGIFADDR, uintptr(unsafe.Pointer(&address)))
	_, _, maskErr := syscall.Syscall(syscall.SYS_IOCTL, uintptr(socket), syscall.SIOCGIFNETMASK, uintptr(unsafe.Pointer(&mask)))
	if addressErr != 0 || maskErr != 0 {
		return netip.Prefix{}, false
	}

	bits, _ := net.IPMask(mask.address[:]).Size()
	return netip.PrefixFrom(netip.AddrFrom4(address.address), bits), true
}
