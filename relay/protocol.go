package relay

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"errors"
	"hash"
	"io"
	"net/netip"
	"strings"
)

const (
	Version            = 1
	MaxMessageBytes    = 8192
	MaxDatagramPayload = 1152
	DatagramOverhead   = 64
	// A short datagram (capability `udp2`) carries the same fields in 23 bytes and a 16-byte tag.
	ShortDatagramOverhead = 39
	shortDatagramMarker   = 0xa0
	shortDatagramSequence = 1<<48 - 1
	// Assisted direct paths: each side reports at most MaxLocalCandidates of its own
	// addresses; a peer list adds the node-observed addresses and stays within MaxPeerCandidates.
	MaxLocalCandidates = 4
	MaxPeerCandidates  = 8
)

const defaultServerVersion = "0.7.56"

// ServerVersion is the release version and can be set at build time with -ldflags -X.
var ServerVersion = defaultServerVersion

// NormalizedServerVersion returns the configured release version or its default.
func NormalizedServerVersion() string {
	if version := strings.TrimSpace(ServerVersion); version != "" {
		return version
	}
	return defaultServerVersion
}

// These credentials authorize routing, never the inner desktop TLS/DTLS session.
// An authenticated info request returns nodeInfo, with online status only for a supplied device ID.
type Message struct {
	// Included only with a negotiated, authenticated exchange probe. An absent
	// sample must never be scored as an idle relay.
	ExchangeLoad  *int    `json:"exchangeLoad,omitempty"`
	ExchangeNonce string  `json:"exchangeNonce,omitempty"`
	ExchangeBoot  string  `json:"exchangeBoot,omitempty"`
	ExchangeProof []byte  `json:"exchangeProof,omitempty"`
	Version       int     `json:"version"`
	Op            string  `json:"op"`
	AccessKey     []byte  `json:"accessKey,omitempty"`
	Ticket        *string `json:"ticket,omitempty"`
	DeviceID      string  `json:"deviceID,omitempty"`
	OwnerKey      []byte  `json:"ownerKey,omitempty"`
	Registration  string  `json:"registration,omitempty"`
	CircuitID     string  `json:"circuitID,omitempty"`
	DatagramID    []byte  `json:"datagramID,omitempty"`
	DatagramKey   []byte  `json:"datagramKey,omitempty"`
	UDPPort       int     `json:"udpPort,omitempty"`
	ProbeUDPPort  int     `json:"probeUDPPort,omitempty"`
	ProbeNonce    []byte  `json:"probeNonce,omitempty"`
	MainProbe     []byte  `json:"mainProbe,omitempty"`
	Error         string  `json:"error,omitempty"`
	// Optional assisted-direct-path capability; omitted fields keep the original wire bytes.
	Assist     bool        `json:"assist,omitempty"`
	Candidates []Candidate `json:"candidates,omitempty"`

	ServerVersion string   `json:"serverVersion,omitempty"`
	Capabilities  []string `json:"capabilities,omitempty"`
	DeviceOnline  *bool    `json:"deviceOnline,omitempty"`

	// Multiplexed sessions: the node issues both on a new session; a client returns both to resume it.
	Session string `json:"session,omitempty"`
	Resume  []byte `json:"resume,omitempty"`

	// A viewer's hint, passed on to the host with `incoming`, that the circuit carries bulk traffic.
	Bulk bool `json:"bulk,omitempty"`
}

// A candidate is an address hint for an assisted direct UDP path, never a routing instruction for the node.
type Candidate struct {
	Kind    string `json:"kind"`
	Address string `json:"address"`
	Port    int    `json:"port"`
}

func normalizeAddress(address netip.Addr) (netip.Addr, bool) {
	if address.Zone() != "" {
		return netip.Addr{}, false
	}
	address = address.Unmap()
	if !address.IsValid() || address.IsUnspecified() || address.IsMulticast() ||
		address.IsLinkLocalUnicast() || address.IsLinkLocalMulticast() || address.IsInterfaceLocalMulticast() ||
		address == netip.AddrFrom4([4]byte{255, 255, 255, 255}) {
		return netip.Addr{}, false
	}
	return address, true
}

// LocalCandidates validates addresses a client reports about itself. Loopback is never useful to the other Mac.
func LocalCandidates(candidates []Candidate) ([]Candidate, bool) {
	if len(candidates) > MaxLocalCandidates {
		return nil, false
	}
	result := make([]Candidate, 0, len(candidates))
	for _, candidate := range candidates {
		parsed, err := netip.ParseAddr(candidate.Address)
		address, ok := normalizeAddress(parsed)
		if err != nil || !ok || address.IsLoopback() || candidate.Kind != "host" || candidate.Port < 1 || candidate.Port > 65535 ||
			strings.ContainsAny(candidate.Address, "%/") {
			return nil, false
		}
		result = append(result, Candidate{Kind: "host", Address: address.String(), Port: candidate.Port})
	}
	return result, true
}

// ReflexiveCandidate describes the source address the node observed for an authenticated datagram.
func ReflexiveCandidate(address netip.AddrPort) (Candidate, bool) {
	normalized, ok := normalizeAddress(address.Addr())
	if !ok || address.Port() == 0 {
		return Candidate{}, false
	}
	return Candidate{Kind: "srflx", Address: normalized.String(), Port: int(address.Port())}, true
}

func ReadMessage(r io.Reader) (Message, error) {
	var prefix [4]byte
	var message Message
	if _, err := io.ReadFull(r, prefix[:]); err != nil {
		return message, err
	}
	n := binary.BigEndian.Uint32(prefix[:])
	if n == 0 || n > MaxMessageBytes {
		return message, errors.New("invalid relay message length")
	}
	data := make([]byte, int(n))
	if _, err := io.ReadFull(r, data); err != nil {
		return message, err
	}
	if err := json.Unmarshal(data, &message); err != nil {
		return message, errors.New("invalid relay message")
	}
	if message.Version != Version {
		return message, errors.New("unsupported relay version")
	}
	return message, nil
}

func WriteMessage(w io.Writer, message Message) error {
	message.Version = Version
	data, err := json.Marshal(message)
	if err != nil || len(data) > MaxMessageBytes {
		return errors.New("invalid relay message")
	}
	var prefix [4]byte
	binary.BigEndian.PutUint32(prefix[:], uint32(len(data)))
	for _, part := range [][]byte{prefix[:], data} {
		for len(part) > 0 {
			n, err := w.Write(part)
			if err != nil {
				return err
			}
			if n == 0 {
				return io.ErrShortWrite
			}
			part = part[n:]
		}
	}
	return nil
}

const ReplayWindowSize = 2048

type ReplayWindow struct {
	highest uint64
	words   [ReplayWindowSize / 64]uint64
}

func (w *ReplayWindow) Accept(sequence uint64) bool {
	if sequence == 0 {
		return false
	}
	if sequence > w.highest {
		distance := sequence - w.highest
		if distance >= ReplayWindowSize {
			w.words = [ReplayWindowSize / 64]uint64{1}
		} else {
			wordShift := int(distance / 64)
			bitShift := uint(distance % 64)
			for i := len(w.words) - 1; i >= 0; i-- {
				if i < wordShift {
					w.words[i] = 0
					continue
				}
				value := w.words[i-wordShift] << bitShift
				if bitShift > 0 && i > wordShift {
					value |= w.words[i-wordShift-1] >> (64 - bitShift)
				}
				w.words[i] = value
			}
			w.words[0] |= 1
		}
		w.highest = sequence
		return true
	}
	distance := w.highest - sequence
	if distance >= ReplayWindowSize {
		return false
	}
	wordIndex := int(distance / 64)
	mask := uint64(1) << uint(distance%64)
	if w.words[wordIndex]&mask != 0 {
		return false
	}
	w.words[wordIndex] |= mask
	return true
}

type Datagram struct {
	Side       byte
	Downstream bool
	Sequence   uint64
	ID         [16]byte
	Payload    []byte
	Short      bool
}

func EncodeDatagram(packet Datagram, key []byte) ([]byte, error) {
	if len(key) != 32 {
		return nil, errors.New("invalid relay datagram")
	}
	return appendDatagram(make([]byte, 0, DatagramOverhead+len(packet.Payload)), packet, hmac.New(sha256.New, key))
}

// appendDatagram encodes packet into dst's spare capacity with a reusable keyed MAC.
func appendDatagram(dst []byte, packet Datagram, mac hash.Hash) ([]byte, error) {
	if packet.Side > 1 || packet.Sequence == 0 || len(packet.Payload) > MaxDatagramPayload {
		return nil, errors.New("invalid relay datagram")
	}
	if packet.Short {
		if packet.Sequence > shortDatagramSequence {
			return nil, errors.New("invalid relay datagram")
		}
		data := append(dst[:0], shortDatagramMarker|packet.Side<<1)
		if packet.Downstream {
			data[0] |= 1
		}
		data = append(data, packet.ID[:]...)
		data = append(binary.BigEndian.AppendUint16(data, uint16(packet.Sequence>>32)), 0, 0, 0, 0)
		binary.BigEndian.PutUint32(data[19:23], uint32(packet.Sequence))
		data = append(data, packet.Payload...)
		var sum [sha256.Size]byte
		mac.Reset()
		mac.Write(data)
		return append(data, mac.Sum(sum[:0])[:16]...), nil
	}
	data := append(dst[:0], make([]byte, 32)...)
	data = append(data, packet.Payload...)
	copy(data[:4], "QDR1")
	data[4] = packet.Side
	if packet.Downstream {
		data[5] = 1
	}
	binary.BigEndian.PutUint64(data[6:14], packet.Sequence)
	copy(data[14:30], packet.ID[:])
	binary.BigEndian.PutUint16(data[30:32], uint16(len(packet.Payload)))
	mac.Reset()
	mac.Write(data)
	return mac.Sum(data), nil
}

func DecodeDatagram(data, key []byte) (Datagram, error) {
	if len(key) != 32 {
		return Datagram{}, errors.New("invalid relay datagram")
	}
	return decodeDatagram(data, hmac.New(sha256.New, key))
}

func decodeDatagram(data []byte, mac hash.Hash) (Datagram, error) {
	var packet Datagram
	if len(data) >= ShortDatagramOverhead && data[0]&^3 == shortDatagramMarker {
		if len(data) > ShortDatagramOverhead+MaxDatagramPayload {
			return packet, errors.New("invalid relay datagram")
		}
		var sum [sha256.Size]byte
		mac.Reset()
		mac.Write(data[:len(data)-16])
		if !hmac.Equal(mac.Sum(sum[:0])[:16], data[len(data)-16:]) {
			return packet, errors.New("unauthenticated relay datagram")
		}
		packet.Short = true
		packet.Side = data[0] >> 1 & 1
		packet.Downstream = data[0]&1 == 1
		copy(packet.ID[:], data[1:17])
		packet.Sequence = uint64(binary.BigEndian.Uint16(data[17:19]))<<32 | uint64(binary.BigEndian.Uint32(data[19:23]))
		if packet.Sequence == 0 {
			return packet, errors.New("invalid relay sequence")
		}
		packet.Payload = data[23 : len(data)-16]
		return packet, nil
	}
	if len(data) < DatagramOverhead || len(data) > DatagramOverhead+MaxDatagramPayload ||
		string(data[:4]) != "QDR1" || data[4] > 1 || data[5] > 1 ||
		int(binary.BigEndian.Uint16(data[30:32])) != len(data)-DatagramOverhead {
		return packet, errors.New("invalid relay datagram")
	}
	var sum [sha256.Size]byte
	mac.Reset()
	mac.Write(data[:len(data)-32])
	if !hmac.Equal(mac.Sum(sum[:0]), data[len(data)-32:]) {
		return packet, errors.New("unauthenticated relay datagram")
	}
	packet.Side = data[4]
	packet.Downstream = data[5] == 1
	packet.Sequence = binary.BigEndian.Uint64(data[6:14])
	if packet.Sequence == 0 {
		return packet, errors.New("invalid relay sequence")
	}
	copy(packet.ID[:], data[14:30])
	packet.Payload = data[32 : len(data)-32]
	return packet, nil
}
