package relay

import (
	"encoding/binary"
	"errors"
	"io"
)

// ExchangeLinkCapability is negotiated only on a fresh, pinned TLS connection.
// It multiplexes local TCP sockets, with ordered segment boundaries. A frame's
// header, acknowledgements and ticket messages never enter the byte meter.
const (
	ExchangeAssistCapability    = "exchangeAssist1"
	ExchangeLinkCapability      = "exchangeLink1"
	ExchangeDrainCapability     = "exchangeDrain1"
	ExchangePacketAckCapability = "exchangePacketAck1"
	ExchangeMaxPacketAcks       = 4096
	ExchangeMaxChunk            = 32 << 10
	ExchangeWindow              = 512 << 10
	ExchangeMaxStreams          = 16
)

type ExchangeOp byte

const (
	ExchangeOpen ExchangeOp = iota + 1
	ExchangeReady
	ExchangeUpload
	ExchangeAck
	ExchangeDownload
	ExchangeClose
	ExchangeClosed
	ExchangeSeal
	ExchangeRenew
	ExchangeResumed
	ExchangeFinish
	ExchangeDone
	ExchangeUDP
	ExchangeUDPReady
	ExchangeUDPUnavailable
	ExchangeRollover
	ExchangePacketAcks
	ExchangeAssist
	ExchangePeerCandidates
)

var ErrExchangeFrame = errors.New("invalid relay exchange frame")

type ExchangeFrame struct {
	Op     ExchangeOp
	Stream uint32
	Data   []byte
}

func validExchangeHeader(op ExchangeOp, id uint32, size int) bool {
	switch op {
	case ExchangeOpen, ExchangeReady, ExchangeClose, ExchangeClosed:
		return id > 0 && size == 0
	case ExchangeUpload, ExchangeDownload:
		return id > 0 && size > 0 && size <= ExchangeMaxChunk
	case ExchangeAck:
		return id > 0 && size == 4
	case ExchangePacketAcks:
		return id == 0 && size > 0 && size <= 8*ExchangeMaxPacketAcks && size%8 == 0
	case ExchangePeerCandidates:
		return id == 0 && size > 0 && size <= 1024
	case ExchangeAssist:
		return id == 0 && size == 0
	case ExchangeUDPReady:
		return id == 0 && size == 50
	case ExchangeSeal, ExchangeDone:
		return id == 0 && (size == 0 || size == 12)
	case ExchangeResumed, ExchangeFinish, ExchangeUDP, ExchangeUDPUnavailable, ExchangeRollover:
		return id == 0 && size == 0
	case ExchangeRenew:
		return id == 0 && size > 0 && size <= maxTicketBytes
	}
	return false
}

func ReadExchangeFrame(r io.Reader) (ExchangeFrame, error) {
	var header [7]byte
	var m ExchangeFrame
	if _, err := io.ReadFull(r, header[:]); err != nil {
		return m, err
	}
	m.Op = ExchangeOp(header[0])
	m.Stream = binary.BigEndian.Uint32(header[1:5])
	size := int(binary.BigEndian.Uint16(header[5:]))
	if !validExchangeHeader(m.Op, m.Stream, size) {
		return ExchangeFrame{}, ErrExchangeFrame
	}
	if size > 0 {
		m.Data = make([]byte, size)
		if _, err := io.ReadFull(r, m.Data); err != nil {
			return ExchangeFrame{}, err
		}
	}
	return m, nil
}

func WriteExchangeFrame(w io.Writer, m ExchangeFrame) error {
	if !validExchangeHeader(m.Op, m.Stream, len(m.Data)) {
		return ErrExchangeFrame
	}
	// Emit one TLS write so small input packets do not double the record count.
	data := make([]byte, 7+len(m.Data))
	data[0] = byte(m.Op)
	binary.BigEndian.PutUint32(data[1:5], m.Stream)
	binary.BigEndian.PutUint16(data[5:7], uint16(len(m.Data)))
	copy(data[7:], m.Data)
	for len(data) > 0 {
		n, err := w.Write(data)
		if err != nil {
			return err
		}
		if n <= 0 || n > len(data) {
			return io.ErrShortWrite
		}
		data = data[n:]
	}
	return nil
}
