package lan

import (
	"context"
	"encoding/binary"
	"errors"
	"net"
	"net/netip"
)

var ErrElsewhere = errors.New("this host is not on that network")

type DialFunc func(ctx context.Context, network, address string) (net.Conn, error)

func Broadcast(address netip.Prefix) (netip.Addr, error) {
	if !address.Addr().Is4() || !address.Addr().IsPrivate() {
		return netip.Addr{}, errors.New("address must be a private IPv4 address with its prefix length")
	}

	last := address.Addr().As4()
	binary.BigEndian.PutUint32(last[:], binary.BigEndian.Uint32(last[:])|^uint32(0)>>address.Bits())
	broadcast := netip.AddrFrom4(last)
	if !broadcast.IsPrivate() {
		return netip.Addr{}, errors.New("the prefix length is too short for a private network")
	}
	return broadcast, nil
}

// Opening a UDP socket sends nothing, but gives it the address of the interface that leads to the network.
func Connect(ctx context.Context, dial DialFunc, address netip.Prefix) (net.Conn, error) {
	broadcast, err := Broadcast(address)
	if err != nil {
		return nil, err
	}

	conn, err := dial(ctx, "udp4", netip.AddrPortFrom(broadcast, 9).String())
	if err != nil {
		return nil, ErrElsewhere
	}
	if !address.Contains(conn.LocalAddr().(*net.UDPAddr).AddrPort().Addr()) {
		conn.Close()
		return nil, ErrElsewhere
	}
	return conn, nil
}
