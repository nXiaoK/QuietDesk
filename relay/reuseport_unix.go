//go:build (linux && (amd64 || arm64)) || darwin

package relay

import (
	"context"
	"net"
	"runtime"
	"syscall"
)

// ListenDatagrams binds count UDP sockets to one address. Linux spreads flows across them by
// source address, so each can be read on its own core and a flow keeps its packet order.
func ListenDatagrams(address string, count int) ([]net.PacketConn, error) {
	// SO_REUSEPORT, which package syscall does not name on every platform.
	option := 0xf
	if runtime.GOOS == "darwin" {
		option = 0x200
	}
	config := net.ListenConfig{Control: func(_, _ string, raw syscall.RawConn) error {
		var failure error
		if err := raw.Control(func(fd uintptr) {
			failure = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, option, 1)
		}); err != nil {
			return err
		}
		return failure
	}}
	if count <= 1 {
		socket, err := net.ListenPacket("udp", address)
		if err != nil {
			return nil, err
		}
		return []net.PacketConn{socket}, nil
	}
	var sockets []net.PacketConn
	for len(sockets) < count {
		socket, err := config.ListenPacket(context.Background(), "udp", address)
		if err != nil {
			for _, opened := range sockets {
				opened.Close()
			}
			return nil, err
		}
		sockets = append(sockets, socket)
		address = socket.LocalAddr().String()
	}
	return sockets, nil
}
