package relay

import (
	"errors"
	"net"
	"syscall"
	"time"
)

// A socket left open without its reader can still attract flows on a shared
// port. Retire just this shard. The other readers keep their live leases.
func (s *Server) retireDatagramReader(conn net.PacketConn, probe bool) {
	s.mu.Lock()
	if probe {
		s.probeReader = false
	} else if s.udpReaders > 0 {
		s.udpReaders--
	}
	closed := s.closed
	s.mu.Unlock()
	if !closed {
		conn.Close()
	}
}

func (s *Server) retryDatagramRead(err error, previous time.Duration) time.Duration {
	var done <-chan struct{}
	if s.lifetime != nil {
		done = s.lifetime.Done()
	}
	if errors.Is(err, net.ErrClosed) || (s.lifetime != nil && s.lifetime.Err() != nil) {
		return 0
	}
	s.udpReadErrors.Add(1)
	var network net.Error
	if !errors.Is(err, syscall.ENOBUFS) && !errors.Is(err, syscall.EINTR) &&
		!errors.Is(err, syscall.EAGAIN) && !errors.Is(err, syscall.EMSGSIZE) &&
		!errors.Is(err, syscall.ECONNRESET) && !errors.Is(err, syscall.ECONNREFUSED) &&
		!errors.Is(err, syscall.ENETUNREACH) && !errors.Is(err, syscall.EHOSTUNREACH) &&
		!(errors.As(err, &network) && (network.Timeout() || network.Temporary())) {
		return 0
	}
	// Avoid spinning on a persistently full kernel queue. A successful read
	// resets the delay. Shutdown always interrupts this wait.
	delay := min(250*time.Millisecond, max(time.Millisecond, 2*previous))
	select {
	case <-done:
		return 0
	case <-time.After(delay):
		return delay
	}
}
