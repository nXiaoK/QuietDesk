package kernel

import (
	"context"
	"net"
	"testing"
	"time"

	protocol "quietdesk/relay"
)

// The relay stops reading immediately after Finish. Each Closed frame can
// still wake an uploader before the tunnel has received its final Done.
type finishingRelayConn struct {
	net.Conn
	writes int
}

func (c *finishingRelayConn) Write(data []byte) (int, error) {
	c.writes++
	if c.writes != 1 || data[0] != byte(protocol.ExchangeFinish) {
		return 0, net.ErrClosed
	}
	return len(data), nil
}

func TestExchangeFinishIsLastWrite(t *testing.T) {
	for _, mode := range []string{"done", "missing"} {
		t.Run(mode, func(t *testing.T) {
			local, relay := net.Pipe()
			defer local.Close()
			defer relay.Close()
			local.SetDeadline(time.Now().Add(3 * time.Second))
			remote := &finishingRelayConn{Conn: local}
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			stream, app := net.Pipe()
			defer app.Close()
			defer stream.Close()
			socket := &exchangeSocket{id: 1, conn: stream, ready: true}
			link := &ExchangeTunnel{remote: remote, ctx: ctx, cancel: cancel, closed: true,
				streams: map[uint32]*exchangeSocket{1: socket}, wake: make(chan struct{})}
			if !link.send(protocol.ExchangeFrame{Op: protocol.ExchangeFinish}) {
				t.Fatal("finish failed")
			}
			if err := link.handleStream(protocol.ExchangeFrame{Op: protocol.ExchangeClosed, Stream: 1}); err != nil {
				t.Fatal(err)
			}
			// Run the local EOF path before Done, independent of goroutine scheduling.
			link.upload(socket)
			if remote.writes != 1 || ctx.Err() != nil {
				t.Fatal("late stream cleanup interrupted final receipt")
			}
			if mode == "missing" {
				relay.Close()
				if link.receive() == nil {
					t.Fatal("accepted a missing final boundary")
				}
				return
			}
			go func() { _ = protocol.WriteExchangeFrame(relay, protocol.ExchangeFrame{Op: protocol.ExchangeDone}) }()
			if err := link.receive(); err != nil {
				t.Fatal(err)
			}
		})
	}
}
