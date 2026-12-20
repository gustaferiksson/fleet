//go:build !linux

package watch

import (
	"context"
	"log"
	"net"
	"time"
)

func listen(ctx context.Context, addr string) (net.Listener, error) {
	for {
		l, err := net.Listen("tcp", addr)
		if err == nil {
			return l, nil
		}
		log.Printf("listen %s: %v; retrying in 5s", addr, err)

		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(5 * time.Second):
		}
	}
}
