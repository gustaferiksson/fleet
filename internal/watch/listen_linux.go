package watch

import (
	"context"
	"net"
	"syscall"
)

const ipv6Freebind = 78

func listen(ctx context.Context, addr string) (net.Listener, error) {
	config := net.ListenConfig{Control: freebind}
	return config.Listen(ctx, "tcp", addr)
}

func freebind(network, _ string, conn syscall.RawConn) error {
	var sockErr error
	err := conn.Control(func(fd uintptr) {
		if network == "tcp6" {
			sockErr = syscall.SetsockoptInt(int(fd), syscall.SOL_IPV6, ipv6Freebind, 1)
			return
		}
		sockErr = syscall.SetsockoptInt(int(fd), syscall.SOL_IP, syscall.IP_FREEBIND, 1)
	})
	if err != nil {
		return err
	}
	return sockErr
}
