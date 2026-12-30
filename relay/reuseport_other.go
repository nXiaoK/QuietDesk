//go:build !((linux && (amd64 || arm64)) || darwin)

package relay

import "net"

// ListenDatagrams binds one UDP socket; this platform has no flow-preserving way to share a port.
func ListenDatagrams(address string, _ int) ([]net.PacketConn, error) {
	socket, err := net.ListenPacket("udp", address)
	if err != nil {
		return nil, err
	}
	return []net.PacketConn{socket}, nil
}
