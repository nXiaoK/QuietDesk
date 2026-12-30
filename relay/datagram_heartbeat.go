package relay

import "time"

// Report the health of the whole node. These counters cannot attribute
// packet loss to a particular session or replace the end-to-end UDP probe.
type UDPHeartbeat struct {
	Readers     int          `json:"readers"`
	ProbeReader bool         `json:"probeReader"`
	LastForward int64        `json:"lastForward,omitempty"`
	ReadErrors  uint64       `json:"readErrors,omitempty"`
	WriteErrors uint64       `json:"writeErrors,omitempty"`
	Recent      *UDPInterval `json:"recent,omitempty"`
}

type UDPInterval struct {
	Seconds     int64  `json:"seconds"`
	Bytes       uint64 `json:"bytes"`
	Limited     uint64 `json:"limited"`
	ReadErrors  uint64 `json:"readErrors"`
	WriteErrors uint64 `json:"writeErrors"`
}

type udpSample struct {
	at   time.Time
	load Snapshot
}

func (s udpSample) healthSince(previous *udpSample) *UDPHeartbeat {
	curr := s.load
	h := &UDPHeartbeat{Readers: curr.UDPReaders, ProbeReader: curr.UDPProbeReader,
		LastForward: curr.LastUDPForwardUnix, ReadErrors: curr.UDPReadErrors, WriteErrors: curr.UDPWriteErrors}
	if previous == nil {
		return h
	}
	prev := previous.load
	seconds := int64(s.at.Sub(previous.at) / time.Second)
	if seconds < 1 || seconds > 86400 || curr.ForwardedDatagramBytes < prev.ForwardedDatagramBytes ||
		curr.RateLimitedDatagrams < prev.RateLimitedDatagrams || curr.UDPReadErrors < prev.UDPReadErrors || curr.UDPWriteErrors < prev.UDPWriteErrors {
		return h
	}
	h.Recent = &UDPInterval{Seconds: seconds, Bytes: curr.ForwardedDatagramBytes - prev.ForwardedDatagramBytes,
		Limited:    curr.RateLimitedDatagrams - prev.RateLimitedDatagrams,
		ReadErrors: curr.UDPReadErrors - prev.UDPReadErrors, WriteErrors: curr.UDPWriteErrors - prev.UDPWriteErrors}
	return h
}

func (h UDPHeartbeat) valid(b Heartbeat) bool {
	if h.Readers < 0 || h.Readers > 65536 || h.LastForward < 0 || h.LastForward > 253402300799 {
		return false
	}
	d := h.Recent
	return d == nil || d.Seconds > 0 && d.Seconds <= 86400 && d.Bytes <= b.ForwardedDatagramBytes &&
		d.Limited <= b.RateLimitedDatagrams && d.ReadErrors <= h.ReadErrors && d.WriteErrors <= h.WriteErrors
}
