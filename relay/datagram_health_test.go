package relay

import (
	"errors"
	"net"
	"slices"
	"syscall"
	"testing"
	"time"
)

type faultingReader struct {
	net.PacketConn
	faults []error
}

func (c *faultingReader) ReadFrom(b []byte) (int, net.Addr, error) {
	if len(c.faults) > 0 {
		err := c.faults[0]
		c.faults = c.faults[1:]
		return 0, nil, err
	}
	return c.PacketConn.ReadFrom(b)
}

func TestDatagramReadersResumeAndRetireSeparately(t *testing.T) {
	server, err := NewServer(Config{AccessKey: randomKey(t)})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { server.Close() })
	listen := func() net.PacketConn {
		c, err := net.ListenPacket("udp4", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { c.Close() })
		return c
	}
	transient := &faultingReader{listen(), []error{
		&net.OpError{Op: "read", Net: "udp", Err: syscall.ENOBUFS}, syscall.EINTR, syscall.ECONNREFUSED,
	}}
	failed := func() *faultingReader {
		return &faultingReader{listen(), []error{errors.New("permanent read failure")}}
	}
	server.udp, server.udpReaders = transient, 2
	server.probeUDP, server.probeReader = failed(), true
	server.serveUDP(failed())
	if server.Snapshot().UDPReaders != 1 || !slices.Contains(server.capabilities(), "dualProbe") {
		t.Fatal("one failed shard disabled the other reader")
	}
	server.serveProbeUDP(server.probeUDP)
	if server.Snapshot().UDPProbeReader || slices.Contains(server.capabilities(), "dualProbe") || !slices.Contains(server.capabilities(), "udp") {
		t.Fatal("failed auxiliary reader changed main UDP support")
	}
	done := make(chan struct{})
	go func() { defer close(done); server.serveUDP(transient) }()
	if _, err := listen().WriteTo([]byte("invalid after retry"), transient.LocalAddr()); err != nil {
		t.Fatal(err)
	}
	until(t, func() bool { return server.Snapshot().RejectedDatagrams == 1 })
	if status := server.Snapshot(); status.UDPReadErrors != 5 || status.UDPReaders != 1 {
		t.Fatal("temporary datagram errors did not recover", status)
	}
	transient.Close()
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("closed reader did not exit")
	}
	if status := server.Snapshot(); status.UDPReaders != 0 || status.UDPReadErrors != 5 || slices.Contains(server.capabilities(), "udp") {
		t.Fatal("no reader remains for advertised UDP", status)
	}
}

func TestDatagramReadBackoffStopsOnShutdown(t *testing.T) {
	server, err := NewServer(Config{AccessKey: randomKey(t)})
	if err != nil {
		t.Fatal(err)
	}
	delay := 250 * time.Millisecond
	server.Close()
	if server.retryDatagramRead(syscall.ENOBUFS, delay) != 0 {
		t.Fatal("reader retried during shutdown")
	}
}
