package relay

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"hash"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type Config struct {
	AccessKey        []byte
	TicketKeys       map[string]ed25519.PublicKey
	TicketIssuer     string
	NodeID           string
	StatePath        string
	MaxConnections   int
	MaxDevices       int
	HandshakeTimeout time.Duration
	IdleTimeout      time.Duration
	TunnelTimeout    time.Duration
	// RegistrationGrace keeps established circuits and datagram leases after their
	// host registration drops, so a host that registers again can keep them.
	RegistrationGrace time.Duration
	// DatagramReadyTimeout bounds the wait for a host's first authenticated datagram.
	DatagramReadyTimeout time.Duration
	UsageURL             string
	ExchangeOnly         bool // Enrolled nodes sign exchange receipts locally and have no managed usage secret.
	ManagementProxy      string
	ProxyEpoch           string
	UsageKey             []byte
	Updates              *NodeUpdates
	ticketNow            func() time.Time
	usageClient          *http.Client
}

type Snapshot struct {
	ManagementReady        bool    `json:"managementReady,omitempty"`
	SlotsUsed              int     `json:"slotsUsed"`
	SlotCapacity           int     `json:"slotCapacity"`
	SlotRejections         uint64  `json:"slotRejections"`
	Connections            int     `json:"connections"`
	OnlineDevices          int     `json:"onlineDevices"`
	PendingTunnels         int     `json:"pendingTunnels"`
	ActiveTunnels          int     `json:"activeTunnels"`
	DatagramSessions       int     `json:"datagramSessions"`
	ForwardedDatagramBytes uint64  `json:"forwardedDatagramBytes"`
	RejectedDatagrams      uint64  `json:"rejectedDatagrams"`
	AssistedLeases         int     `json:"assistedLeases"`
	AcceptedTickets        *uint64 `json:"acceptedTickets,omitempty"`
	RejectedTickets        *uint64 `json:"rejectedTickets,omitempty"`
	RateLimitedDatagrams   uint64  `json:"rateLimitedDatagrams,omitempty"`
	UDPReaders             int     `json:"udpReaders"`
	UDPProbeReader         bool    `json:"udpProbeReader"`
	UDPReadErrors          uint64  `json:"udpReadErrors,omitempty"`
	UDPWriteErrors         uint64  `json:"udpWriteErrors,omitempty"`
	LastUDPForwardUnix     int64   `json:"lastUdpForwardUnix,omitempty"`
}

type Server struct {
	cfg           Config
	ticketTCPIdle time.Duration
	mu            sync.RWMutex
	persistMu     sync.Mutex
	storageFault  string
	hosts         map[string]*host
	ticketHosts   map[string]*host
	owners        map[string]string
	pendingOwners map[string]bool
	circuits      map[string]*circuit
	datagrams     map[[16]byte]*datagramLease
	connections   map[net.Conn]struct{}
	muxes         map[string]*muxSession
	listener      net.Listener
	udp           net.PacketConn
	// Further sockets on the main UDP port, each read by its own goroutine.
	udpShards       []net.PacketConn
	udpReaders      int
	probeReader     bool
	udpReadErrors   atomic.Uint64
	udpWriteErrors  atomic.Uint64
	lastUDPForward  atomic.Int64
	probeUDP        net.PacketConn
	probeChecks     probeChecks
	closed          bool
	restarting      bool
	slots           chan struct{}
	slotRejections  atomic.Uint64
	activeTunnels   int
	forwarded       atomic.Uint64
	rejected        atomic.Uint64
	acceptedTickets atomic.Uint64
	rejectedTickets atomic.Uint64
	rateDropped     atomic.Uint64
	meters          meterBook
	reporter        *usageReporter
	lifetime        context.Context
	cancel          context.CancelFunc
	closedDone      chan struct{}
	wg              sync.WaitGroup
}

type host struct {
	id           string
	registration string
	conn         net.Conn
	writeMu      sync.Mutex
	registered   chan struct{}
	done         chan struct{}
	assist       bool
	ticket       bool
}

type circuit struct {
	host     *host
	viewer   net.Conn
	accepted chan net.Conn
	done     chan struct{}
	claimed  bool
	active   bool
}

type datagramLease struct {
	link            *exchangeLink
	mu              sync.Mutex
	closed          bool
	host            *host
	keys            [2][32]byte
	macs            [2]hash.Hash
	macMu           [2]sync.Mutex
	addresses       [2]netip.AddrPort
	wireAddresses   [2]netip.AddrPort
	packetAddresses [2]net.Addr
	replay          [2]ReplayWindow
	sequences       [2]uint64
	short           [2]bool
	viewer          net.Conn
	viewerMu        sync.Mutex
	hostReady       chan struct{}
	meter           *ticketMeter
	// Assisted direct paths: both endpoints must have negotiated the capability and,
	// after authenticating their desktop session, consented before any address leaves the node.
	assist      bool
	consent     [2]bool
	local       [2][]Candidate
	announced   [2]string
	notify      chan struct{}
	done        chan struct{}
	probePort   int
	probeIPv4   [2]netip.AddrPort
	probeIPv6   [2]netip.AddrPort
	probeReplay [2]ReplayWindow
}

func (lease *datagramLease) wake() {
	select {
	case lease.notify <- struct{}{}:
	default:
	}
}

// Incomplete first lists can consume the next mapping on both NATs before
// either peer has the two observations needed to predict it. Only delay the
// first candidate publication, never consent, media forwarding or a rebind.
func (lease *datagramLease) waitForCandidateUpdate(first bool) bool {
	var deadline <-chan time.Time
	for {
		select {
		case <-lease.done:
			return false
		case <-deadline:
			return true
		case <-lease.notify:
		}
		if !first || lease.probePort == 0 || lease.mappingsReady() {
			return true
		}
		if deadline == nil {
			// Bound the wait even if the auxiliary port is blocked or a peer
			// never probes it. Further notifications cannot extend the window.
			deadline = time.After(300 * time.Millisecond)
		}
	}
}

func (lease *datagramLease) mappingsReady() bool {
	lease.mu.Lock()
	defer lease.mu.Unlock()
	for side, primary := range lease.addresses {
		same, _ := lease.probeMappings(side)
		if !primary.IsValid() || !same.IsValid() {
			return false
		}
	}
	return true
}

func (lease *datagramLease) writeViewer(message Message) error {
	lease.viewerMu.Lock()
	defer lease.viewerMu.Unlock()
	lease.viewer.SetWriteDeadline(time.Now().Add(5 * time.Second))
	return WriteMessage(lease.viewer, message)
}

var devicePattern = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

func NewServer(cfg Config) (*Server, error) {
	if len(cfg.AccessKey) != 0 && len(cfg.AccessKey) != 32 {
		return nil, errors.New("relay access key must contain 32 bytes")
	}
	if len(cfg.AccessKey) == 0 && len(cfg.TicketKeys) == 0 {
		return nil, errors.New("relay access key or ticket public keys are required")
	}
	if len(cfg.TicketKeys) != 0 {
		if !ticketIssuerPattern.MatchString(cfg.TicketIssuer) || !ticketNodePattern.MatchString(cfg.NodeID) {
			return nil, errors.New("invalid relay ticket issuer or node ID")
		}
		owned := make(map[string]ed25519.PublicKey, len(cfg.TicketKeys))
		for kid, key := range cfg.TicketKeys {
			if !ticketKIDPattern.MatchString(kid) || len(key) != ed25519.PublicKeySize {
				return nil, errors.New("invalid relay ticket public key")
			}
			owned[kid] = bytes.Clone(key)
		}
		cfg.TicketKeys = owned
	} else if cfg.TicketIssuer != "" || cfg.NodeID != "" {
		return nil, errors.New("relay ticket issuer and node ID require ticket public keys")
	}
	if cfg.ticketNow == nil {
		cfg.ticketNow = time.Now
	}
	if cfg.MaxConnections == 0 {
		cfg.MaxConnections = 1024
	}
	if cfg.MaxDevices == 0 {
		cfg.MaxDevices = 4096
	}
	if cfg.HandshakeTimeout == 0 {
		cfg.HandshakeTimeout = 5 * time.Second
	}
	ticketTCPIdle := cfg.IdleTimeout
	if cfg.IdleTimeout == 0 {
		cfg.IdleTimeout = 45 * time.Second
		// A QDAX approval can be quiet for 60 seconds. Keep the ticket circuit
		// alive without inspecting the encrypted desktop bytes.
		ticketTCPIdle = 90 * time.Second
	}
	if cfg.TunnelTimeout == 0 {
		cfg.TunnelTimeout = 10 * time.Second
	}
	if cfg.RegistrationGrace == 0 {
		cfg.RegistrationGrace = 30 * time.Second
	}
	if cfg.DatagramReadyTimeout == 0 {
		cfg.DatagramReadyTimeout = 6 * time.Second
	}
	if cfg.MaxConnections < 1 || cfg.MaxConnections > 65536 || cfg.MaxDevices < 1 || cfg.MaxDevices > 65536 || cfg.HandshakeTimeout <= 0 || cfg.IdleTimeout <= 0 || cfg.TunnelTimeout <= 0 ||
		cfg.RegistrationGrace < 0 || cfg.DatagramReadyTimeout < 0 {
		return nil, errors.New("invalid relay resource configuration")
	}
	cfg.AccessKey = append([]byte(nil), cfg.AccessKey...)
	reporter, err := newUsageReporter(cfg)
	if err != nil {
		return nil, err
	}
	cfg.UsageKey = nil
	s := &Server{cfg: cfg, ticketTCPIdle: ticketTCPIdle, hosts: make(map[string]*host), ticketHosts: make(map[string]*host), owners: make(map[string]string), pendingOwners: make(map[string]bool),
		circuits: make(map[string]*circuit), datagrams: make(map[[16]byte]*datagramLease), connections: make(map[net.Conn]struct{}), muxes: make(map[string]*muxSession),
		slots: make(chan struct{}, cfg.MaxConnections), reporter: reporter, closedDone: make(chan struct{}),
		meters: meterBook{limit: max(1024, 4*cfg.MaxConnections), meters: make(map[[32]byte]*ticketMeter)}}
	if len(cfg.AccessKey) != 0 && cfg.StatePath != "" {
		info, err := os.Lstat(cfg.StatePath)
		if err == nil {
			if !info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0 {
				return nil, errors.New("relay state must be a private regular file")
			}
			data, err := ReadPrivateFile(cfg.StatePath, 16*1024*1024)
			if err != nil {
				return nil, err
			}
			var state struct {
				Version int               `json:"version"`
				Owners  map[string]string `json:"owners"`
			}
			if json.Unmarshal(data, &state) != nil || state.Version != 1 || state.Owners == nil || len(state.Owners) > cfg.MaxDevices {
				return nil, errors.New("invalid relay state; original file retained")
			}
			for id, digest := range state.Owners {
				bytes, err := hex.DecodeString(digest)
				if !devicePattern.MatchString(id) || err != nil || len(bytes) != 32 {
					return nil, errors.New("invalid relay owner state")
				}
			}
			s.owners = state.Owners
		} else if !os.IsNotExist(err) {
			return nil, err
		}
	}
	s.lifetime, s.cancel = context.WithCancel(context.Background())
	return s, nil
}

// The TCP listener must already terminate service TLS. Inner desktop TLS is opaque bytes.
func (s *Server) Serve(listener net.Listener, udp net.PacketConn) error {
	return s.ServeWithProbe(listener, udp, nil)
}

// ServeWithProbe optionally listens on a second UDP port for assisted address observations.
func (s *Server) ServeWithProbe(listener net.Listener, udp net.PacketConn, probeUDP net.PacketConn) error {
	if udp == nil {
		return s.ServeDatagrams(listener, nil, probeUDP)
	}
	return s.ServeDatagrams(listener, []net.PacketConn{udp}, probeUDP)
}

// ServeDatagrams serves every socket of udp, which must share one port (see ListenDatagrams).
func (s *Server) ServeDatagrams(listener net.Listener, sockets []net.PacketConn, probeUDP net.PacketConn) error {
	var udp net.PacketConn
	if len(sockets) != 0 {
		udp = sockets[0]
	}
	s.mu.Lock()
	if s.closed || s.listener != nil {
		s.mu.Unlock()
		return errors.New("relay server cannot restart")
	}
	s.listener = listener
	s.udp = udp
	if udp != nil {
		s.udpShards = sockets[1:]
		s.udpReaders = len(sockets)
	}
	s.probeUDP = probeUDP
	primaryPort, probePort := datagramPort(udp), datagramPort(probeUDP)
	serveProbe := primaryPort != 0 && probePort != 0 && primaryPort != probePort
	s.probeReader = serveProbe
	if udp != nil {
		s.wg.Add(len(sockets))
	}
	if serveProbe {
		s.wg.Add(1)
	}
	if s.reporter != nil {
		if s.cfg.StatePath != "" {
			s.wg.Go(func() { s.reporter.watchExchange(s.lifetime, &s.meters) })
			s.wg.Go(func() { s.reporter.exchangeLoop(s.lifetime, &s.meters, s.cfg.StatePath+".receipts") })
		}
		if !s.cfg.ExchangeOnly {
			s.wg.Go(func() { s.reporter.run(s.lifetime, &s.meters, s.Snapshot, s.restartWhenIdle) })
		}
	}
	s.mu.Unlock()
	if udp != nil {
		go func() { defer s.wg.Done(); s.serveUDP(udp) }()
		for _, shard := range sockets[1:] {
			go func() { defer s.wg.Done(); s.serveUDP(shard) }()
		}
	}
	if serveProbe {
		go func() { defer s.wg.Done(); s.serveProbeUDP(probeUDP) }()
	}
	for {
		conn, err := listener.Accept()
		if err != nil {
			s.mu.Lock()
			closed := s.closed
			s.mu.Unlock()
			if closed {
				return nil
			}
			return err
		}
		select {
		case s.slots <- struct{}{}:
		default:
			s.slotRejections.Add(1)
			conn.Close()
			continue
		}
		s.mu.Lock()
		if s.closed {
			s.mu.Unlock()
			<-s.slots
			conn.Close()
			return nil
		}
		s.connections[conn] = struct{}{}
		s.wg.Add(1)
		s.mu.Unlock()
		go func() {
			defer s.wg.Done()
			defer func() { conn.Close(); s.mu.Lock(); delete(s.connections, conn); s.mu.Unlock(); <-s.slots }()
			s.handle(conn)
		}()
	}
}

// Called under s.mu. Never take the updater lock here: reconcile acquires
// these locks in the other order. Coalesce short idle gaps into one heartbeat.
func (s *Server) notifyUpdateIdleLocked() {
	if u := s.cfg.Updates; u != nil && !s.closed && len(s.circuits) == 0 && len(s.datagrams) == 0 && u.awaitIdle.CompareAndSwap(true, false) {
		u.requestRecheck()
	}
}

// Commit the idle check and the fence against new TCP/UDP transfers under the same lock.
func (s *Server) restartWhenIdle() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || s.restarting || len(s.circuits) != 0 || len(s.datagrams) != 0 {
		return false
	}
	s.restarting = true
	go s.Close()
	return true
}

func (s *Server) RestartForUpdate() bool {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.restarting
}

func (s *Server) Close() error {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		<-s.closedDone
		return nil
	}
	s.closed = true
	listener, udp, probeUDP, shards := s.listener, s.udp, s.probeUDP, s.udpShards
	connections := make([]net.Conn, 0, len(s.connections))
	for conn := range s.connections {
		connections = append(connections, conn)
	}
	sessions := make([]*muxSession, 0, len(s.muxes))
	for _, session := range s.muxes {
		sessions = append(sessions, session)
	}
	s.mu.Unlock()
	s.cancel()
	defer close(s.closedDone)
	if listener != nil {
		listener.Close()
	}
	if udp != nil {
		udp.Close()
	}
	for _, shard := range shards {
		shard.Close()
	}
	if probeUDP != nil {
		probeUDP.Close()
	}
	for _, conn := range connections {
		conn.Close()
	}
	for _, session := range sessions {
		session.kill(net.ErrClosed)
	}
	s.wg.Wait()
	if s.reporter != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if s.cfg.StatePath != "" {
			s.reporter.spool(&s.meters, s.cfg.StatePath+".receipts")
		}
		if !s.cfg.ExchangeOnly {
			_ = s.reporter.report(ctx, &s.meters)
			// Tells the account server to stop assigning this node at once instead of waiting for a failed probe.
			_ = s.reporter.heartbeat(ctx, Snapshot{}, true)
		}
		s.reporter.client.CloseIdleConnections()
	}
	return nil
}

func (s *Server) Snapshot() Snapshot {
	s.mu.RLock()
	defer s.mu.RUnlock()
	pending, assisted := 0, 0
	for _, circuit := range s.circuits {
		if !circuit.active {
			pending++
		}
	}
	for _, lease := range s.datagrams {
		if lease.assist {
			assisted++
		}
	}
	snapshot := Snapshot{
		SlotsUsed: len(s.slots), SlotCapacity: cap(s.slots), SlotRejections: s.slotRejections.Load(),
		Connections: len(s.connections), OnlineDevices: len(s.hosts) + len(s.ticketHosts), PendingTunnels: pending,
		ActiveTunnels: s.activeTunnels, DatagramSessions: len(s.datagrams), ForwardedDatagramBytes: s.forwarded.Load(),
		RejectedDatagrams: s.rejected.Load(), AssistedLeases: assisted,
		RateLimitedDatagrams: s.rateDropped.Load(),
		UDPReaders:           s.udpReaders, UDPProbeReader: s.probeReader,
		UDPReadErrors: s.udpReadErrors.Load(), UDPWriteErrors: s.udpWriteErrors.Load(),
		LastUDPForwardUnix: s.lastUDPForward.Load(),
	}
	if s.reporter != nil {
		snapshot.ManagementReady = s.reporter.lastHeartbeat.Load() > time.Now().Add(-3*heartbeatInterval).Unix()
	}
	if len(s.cfg.TicketKeys) != 0 {
		accepted, rejected := s.acceptedTickets.Load(), s.rejectedTickets.Load()
		snapshot.AcceptedTickets, snapshot.RejectedTickets = &accepted, &rejected
	}
	return snapshot
}

func randomHex() (string, error) {
	var bytes [32]byte
	_, err := rand.Read(bytes[:])
	return hex.EncodeToString(bytes[:]), err
}

func (s *Server) handle(conn net.Conn) {
	secure, ok := conn.(*tls.Conn)
	if !ok {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), s.cfg.HandshakeTimeout)
	err := secure.HandshakeContext(ctx)
	cancel()
	if err != nil {
		return
	}
	s.serve(conn, true)
}

// serve handles one request on a TLS connection or, when direct is false, on a stream of a mux session.
func (s *Server) serve(conn net.Conn, direct bool) {
	conn.SetDeadline(time.Now().Add(s.cfg.HandshakeTimeout))
	message, err := ReadMessage(conn)
	if err != nil {
		return
	}
	if message.Op == "mux" {
		if !direct {
			WriteMessage(conn, Message{Op: "error", Error: "unsupported"})
			return
		}
		// The resume secret was issued to an authenticated client and stands in for its credential,
		// which may have expired since.
		if message.Session != "" {
			s.resumeMux(conn, message)
			return
		}
	}
	ticketAuth := message.Ticket != nil && len(s.cfg.TicketKeys) != 0
	mainProbe := false
	hosts := s.hosts
	var meter *ticketMeter
	if ticketAuth {
		now := s.cfg.ticketNow().Unix()
		ticket, valid := verifyRelayTicket(*message.Ticket, s.cfg.TicketKeys, s.cfg.TicketIssuer, s.cfg.NodeID, now)
		if !valid || !ticket.allows(message) || ticket.Version == 2 && (s.reporter == nil || ticket.Boot != s.reporter.boot || s.cfg.StatePath == "") {
			s.rejectedTickets.Add(1)
			WriteMessage(conn, Message{Op: "error", Error: "unauthorized"})
			return
		}
		s.acceptedTickets.Add(1)
		if message.Op == "exchange" {
			if !direct || !slices.Contains(message.Capabilities, ExchangeLinkCapability) {
				WriteMessage(conn, Message{Op: "error", Error: "unsupported"})
				return
			}
			s.exchangeLink(conn, *message.Ticket, ticket, message.Capabilities)
			return
		}
		mainProbe = direct && message.Op == "info" && ticket.Kind == "viewer" &&
			ticket.Device == HealthProbeDevice && ticket.targetDevice == HealthProbeDevice &&
			slices.Contains(message.Capabilities, MainProbeCapability)
		hosts = s.ticketHosts
		if message.Op == "connect" || message.Op == "datagram" {
			meter, valid = s.meters.acquire(*message.Ticket, ticket, s.reporter != nil && !s.cfg.ExchangeOnly, now)
			if !valid {
				WriteMessage(conn, Message{Op: "error", Error: "capacity"})
				return
			}
			defer meter.reference(-1)
		}
		if message.Op == "info" && !ticket.allowsOnlineStatus(message.DeviceID) {
			message.DeviceID = ""
		}
	} else {
		if len(message.AccessKey) != 32 || subtle.ConstantTimeCompare(message.AccessKey, s.cfg.AccessKey) != 1 {
			WriteMessage(conn, Message{Op: "error", Error: "unauthorized"})
			return
		}
		message.DeviceID = strings.ToLower(message.DeviceID)
		if (message.Op != "info" && message.Op != "mux" || message.DeviceID != "") && !devicePattern.MatchString(message.DeviceID) {
			WriteMessage(conn, Message{Op: "error", Error: "protocol"})
			return
		}
		if message.Op == "register" && len(message.OwnerKey) != 32 {
			WriteMessage(conn, Message{Op: "error", Error: "protocol"})
			return
		}
	}
	message.Ticket, message.AccessKey = nil, nil
	switch message.Op {
	case "register":
		s.register(conn, message, hosts, ticketAuth)
	case "connect":
		idle := s.cfg.IdleTimeout
		if ticketAuth {
			idle = s.ticketTCPIdle
		}
		s.connect(conn, message, hosts, idle, meter)
	case "accept":
		s.accept(conn, message, hosts)
	case "datagram":
		s.openDatagram(conn, message, hosts, meter, nil)
	case "info":
		s.nodeInfo(conn, message, hosts, ticketAuth, mainProbe)
	case "mux":
		s.openMux(conn)
	default:
		WriteMessage(conn, Message{Op: "error", Error: "unsupported"})
	}
}

// openMux turns an authenticated connection into the first transport of a new session.
func (s *Server) openMux(conn net.Conn) {
	id, err := randomHex()
	secret := make([]byte, 32)
	if _, secretErr := rand.Read(secret); err != nil || secretErr != nil {
		return
	}
	session := newMuxSession(id, secret, false)
	session.ended = func() { s.mu.Lock(); delete(s.muxes, id); s.mu.Unlock() }
	session.accept = func(stream *muxStream) {
		s.mu.Lock()
		if s.closed {
			s.mu.Unlock()
			stream.reset()
			return
		}
		select {
		case s.slots <- struct{}{}:
		default:
			s.slotRejections.Add(1)
			s.mu.Unlock()
			stream.reset()
			return
		}
		s.wg.Add(1)
		s.mu.Unlock()
		go func() {
			defer s.wg.Done()
			defer func() { stream.Close(); <-s.slots }()
			s.serve(stream, false)
		}()
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.muxes[id] = session
	s.wg.Add(1)
	s.mu.Unlock()
	go func() { defer s.wg.Done(); session.write() }()
	if WriteMessage(conn, Message{Op: "muxReady", Session: id, Resume: secret,
		ServerVersion: NormalizedServerVersion(), Capabilities: s.capabilities()}) != nil {
		session.kill(errMuxExpired)
		return
	}
	s.serveMux(session, conn, false)
}

func (s *Server) resumeMux(conn net.Conn, message Message) {
	s.mu.RLock()
	session := s.muxes[message.Session]
	s.mu.RUnlock()
	if session == nil || subtle.ConstantTimeCompare(message.Resume, session.secret) != 1 {
		WriteMessage(conn, Message{Op: "error", Error: "expired"})
		return
	}
	if WriteMessage(conn, Message{Op: "muxReady", Session: session.id}) == nil {
		s.serveMux(session, conn, true)
	}
}

// serveMux reads one transport of a session. A session left without a transport for the
// registration grace is closed together with all of its streams; one that holds no stream
// has nothing to resume and is closed at once.
func (s *Server) serveMux(session *muxSession, conn net.Conn, resume bool) {
	attached := session.attach(conn, resume)
	if attached == 0 {
		return
	}
	conn.SetDeadline(time.Time{})
	session.read(conn, s.cfg.IdleTimeout)
	expire := func() {
		session.mu.Lock()
		expired := session.attached == attached && session.conn == nil
		session.mu.Unlock()
		if expired {
			session.kill(errMuxExpired)
		}
	}
	session.mu.Lock()
	empty := len(session.streams) == 0
	session.mu.Unlock()
	if empty {
		expire()
	} else {
		time.AfterFunc(s.cfg.RegistrationGrace, expire)
	}
}

func (s *Server) capabilities() []string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	capabilities := []string{"tcp", "info", "mux1"}
	if s.udpReaders > 0 {
		capabilities = append(capabilities, "udp", "assist", "udp2")
		if s.probeReader {
			capabilities = append(capabilities, "dualProbe")
		}
	}
	if len(s.cfg.TicketKeys) != 0 {
		capabilities = append(capabilities, "ticket")
	}
	if s.cfg.RegistrationGrace > 0 {
		capabilities = append(capabilities, "retain")
	}
	return capabilities
}

func (s *Server) nodeInfo(conn net.Conn, request Message, hosts map[string]*host, ticketAuth, mainProbe bool) {
	response := Message{Op: "nodeInfo", ServerVersion: NormalizedServerVersion(), Capabilities: s.capabilities()}
	if ticketAuth {
		if s.reporter != nil && s.cfg.StatePath != "" && ValidUsageID(request.ExchangeNonce) && slices.Contains(request.Capabilities, "exchange2") {
			if slices.Contains(request.Capabilities, "exchangeQuality1") && cap(s.slots) > 0 {
				load := int(1000 * int64(len(s.slots)) / int64(cap(s.slots)))
				response.ExchangeLoad = &load
				response.ExchangeNonce = request.ExchangeNonce
				response.Capabilities = append(response.Capabilities, "exchangeQuality1", ExchangeLinkCapability)
			}
			response.ExchangeBoot = s.reporter.boot
			response.ExchangeProof = ed25519.Sign(ExchangeKey(s.reporter.key), ExchangeChallenge(s.cfg.NodeID, response.ExchangeBoot, request.ExchangeNonce))
			response.Capabilities = append(response.Capabilities, "exchange2")
		}
		if slices.Contains(request.Capabilities, "rate1") {
			response.Capabilities = append(response.Capabilities, "rate1")
		}
		if s.reporter != nil && !s.cfg.ExchangeOnly && slices.Contains(request.Capabilities, "usage1") {
			response.Capabilities = append(response.Capabilities, "usage1")
		}
	}
	if request.DeviceID != "" {
		s.mu.RLock()
		online := hosts[request.DeviceID] != nil
		s.mu.RUnlock()
		response.DeviceOnline = &online
	}
	if mainProbe && slices.Contains(response.Capabilities, "udp") {
		s.probeChecks.prepareMain(conn.RemoteAddr(), &response, time.Now())
	}
	if ticketAuth && slices.Contains(request.Capabilities, "probeCheck1") && slices.Contains(response.Capabilities, "dualProbe") {
		s.probeChecks.respond(conn, response, s.lifetime.Done())
		return
	}
	WriteMessage(conn, response)
}

func writeOwnersState(statePath string, owners map[string]string) error {
	if err := os.MkdirAll(filepath.Dir(statePath), 0700); err != nil {
		return err
	}
	parent, err := os.Lstat(filepath.Dir(statePath))
	if err != nil || !parent.IsDir() || parent.Mode().Perm()&0077 != 0 {
		return errors.New("relay state directory must be private and must not be a symlink")
	}
	if info, err := os.Lstat(statePath); err == nil && (!info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0) {
		return errors.New("unsafe relay state file")
	} else if err != nil && !os.IsNotExist(err) {
		return err
	}
	data, err := json.Marshal(struct {
		Version int               `json:"version"`
		Owners  map[string]string `json:"owners"`
	}{1, owners})
	if err != nil {
		return err
	}
	file, err := os.CreateTemp(filepath.Dir(statePath), ".relay-state-*")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	if err = file.Chmod(0600); err == nil {
		_, err = file.Write(data)
	}
	if err == nil {
		err = file.Sync()
	}
	closeErr := file.Close()
	if err == nil {
		err = closeErr
	}
	if err == nil {
		err = os.Rename(file.Name(), statePath)
	}
	if err != nil {
		return err
	}
	directory, err := os.Open(filepath.Dir(statePath))
	if err != nil {
		return err
	}
	err = directory.Sync()
	directory.Close()
	return err
}

// addAccessHost preserves the durable ownership claim for shared-key clients.
func (s *Server) addAccessHost(h *host, ownerKey []byte) (string, bool) {
	owner := sha256.Sum256(ownerKey)
	digest := hex.EncodeToString(owner[:])
	s.mu.Lock()
	code := ""
	needPersist := false
	if stored, exists := s.owners[h.id]; exists && subtle.ConstantTimeCompare([]byte(stored), []byte(digest)) != 1 {
		code = "owner_mismatch"
	} else if s.hosts[h.id] != nil || s.pendingOwners[h.id] {
		code = "busy"
	} else if !exists && len(s.owners)+len(s.pendingOwners) >= s.cfg.MaxDevices {
		code = "capacity"
	} else if exists || s.cfg.StatePath == "" {
		if !exists {
			s.owners[h.id] = digest
		}
		s.hosts[h.id] = h
	} else {
		s.pendingOwners[h.id] = true
		needPersist = true
	}
	s.mu.Unlock()
	if needPersist {
		s.persistMu.Lock()
		s.mu.RLock()
		owners := make(map[string]string, len(s.owners)+1)
		for key, value := range s.owners {
			owners[key] = value
		}
		s.mu.RUnlock()
		owners[h.id] = digest
		persistErr := writeOwnersState(s.cfg.StatePath, owners)
		s.mu.Lock()
		delete(s.pendingOwners, h.id)
		if persistErr != nil {
			code = "storage"
			// Reported once per distinct cause: every registration would otherwise repeat it.
			if cause := persistErr.Error(); cause != s.storageFault {
				s.storageFault = cause
				fmt.Fprintln(os.Stderr, "Relay cannot save device registrations:", cause)
			}
		} else {
			s.storageFault = ""
			s.owners[h.id] = digest
			if s.closed {
				s.mu.Unlock()
				s.persistMu.Unlock()
				return "", false
			}
			s.hosts[h.id] = h
		}
		s.mu.Unlock()
		s.persistMu.Unlock()
	}
	return code, true
}

func (s *Server) addTicketHost(h *host) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ticketHosts[h.id] != nil {
		return "busy"
	}
	if len(s.ticketHosts) >= s.cfg.MaxDevices {
		return "capacity"
	}
	s.ticketHosts[h.id] = h
	return ""
}

func (s *Server) register(conn net.Conn, message Message, hosts map[string]*host, ticketAuth bool) {
	registration, err := randomHex()
	if err != nil {
		return
	}
	h := &host{id: message.DeviceID, registration: registration, conn: conn, registered: make(chan struct{}),
		done: make(chan struct{}), assist: message.Assist, ticket: ticketAuth}
	var code string
	if ticketAuth {
		code = s.addTicketHost(h)
	} else {
		var open bool
		code, open = s.addAccessHost(h, message.OwnerKey)
		if !open {
			return
		}
	}
	if code != "" {
		WriteMessage(conn, Message{Op: "error", Error: code})
		return
	}
	s.adoptOrphans(h)
	defer func() {
		close(h.done)
		s.mu.Lock()
		if hosts[h.id] == h {
			delete(hosts, h.id)
		}
		// Established circuits and leases outlive a registration blip for a bounded grace.
		retained := false
		var closeConnections []net.Conn
		for _, pending := range s.circuits {
			if pending.host != h {
				continue
			}
			if pending.active && !s.closed {
				retained = true
			} else {
				closeConnections = append(closeConnections, pending.viewer)
			}
		}
		for id, lease := range s.datagrams {
			if lease.host != h {
				continue
			}
			lease.mu.Lock()
			established := lease.addresses[1].IsValid()
			if !established || s.closed {
				lease.closed = true
			}
			lease.mu.Unlock()
			if established && !s.closed {
				retained = true
			} else {
				delete(s.datagrams, id)
				closeConnections = append(closeConnections, lease.viewer)
			}
		}
		if retained {
			s.wg.Add(1)
		}
		s.mu.Unlock()
		for _, connection := range closeConnections {
			connection.Close()
		}
		if retained {
			go func() { defer s.wg.Done(); s.releaseOrphans(h) }()
		}
	}()
	conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
	if WriteMessage(conn, Message{Op: "registered", Registration: registration,
		ServerVersion: NormalizedServerVersion(), Capabilities: s.capabilities()}) != nil {
		return
	}
	close(h.registered)
	for {
		conn.SetReadDeadline(time.Now().Add(s.cfg.IdleTimeout))
		request, err := ReadMessage(conn)
		if err != nil {
			return
		}
		switch {
		case request.Op == "ping":
			if h.send(Message{Op: "pong"}) != nil {
				return
			}
		case request.Op == "assist" && h.assist:
			// A lease may close while its consent is in flight; never drop the registration for that.
			s.acceptAssist(h, request.DatagramID, 1, request.Candidates)
		default:
			return
		}
	}
}

// mac returns the reusable keyed MAC of one side; the caller holds macMu[side].
func (l *datagramLease) mac(side byte) hash.Hash {
	if l.macs[side] == nil {
		l.macs[side] = hmac.New(sha256.New, l.keys[side][:])
	}
	return l.macs[side]
}

// adoptOrphans moves circuits and leases retained from this device's previous registration to h.
func (s *Server) adoptOrphans(h *host) {
	orphan := func(previous *host) bool {
		if previous == h || previous.id != h.id || previous.ticket != h.ticket {
			return false
		}
		select {
		case <-previous.done:
			return true
		default:
			return false
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, pending := range s.circuits {
		if orphan(pending.host) {
			pending.host = h
		}
	}
	for _, lease := range s.datagrams {
		if orphan(lease.host) {
			lease.host = h
			lease.mu.Lock()
			// Delivery to the previous control stream says nothing about the new one.
			lease.announced[1] = ""
			if !h.assist {
				lease.consent[1] = false
				lease.local[1] = nil
			}
			if lease.assist && lease.consent[0] && lease.consent[1] && !lease.closed {
				lease.wake()
			}
			lease.mu.Unlock()
		}
	}
}

// releaseOrphans closes what a departed registration still owns once the grace has passed.
func (s *Server) releaseOrphans(h *host) {
	timer := time.NewTimer(s.cfg.RegistrationGrace)
	defer timer.Stop()
	select {
	case <-timer.C:
	case <-s.lifetime.Done():
	}
	s.mu.Lock()
	var closeConnections []net.Conn
	for _, pending := range s.circuits {
		if pending.host == h {
			closeConnections = append(closeConnections, pending.viewer)
		}
	}
	for id, lease := range s.datagrams {
		if lease.host == h {
			lease.mu.Lock()
			lease.closed = true
			lease.mu.Unlock()
			delete(s.datagrams, id)
			closeConnections = append(closeConnections, lease.viewer)
		}
	}
	s.mu.Unlock()
	for _, connection := range closeConnections {
		connection.Close()
	}
}

// acceptAssist records one side's consent and self-reported candidates for a negotiated lease.
func (s *Server) acceptAssist(h *host, datagramID []byte, side byte, candidates []Candidate) bool {
	local, ok := LocalCandidates(candidates)
	if !ok || len(datagramID) != 16 {
		return false
	}
	var id [16]byte
	copy(id[:], datagramID)
	s.mu.RLock()
	lease := s.datagrams[id]
	if lease == nil || !lease.assist || lease.host != h {
		s.mu.RUnlock()
		return false
	}
	lease.mu.Lock()
	lease.consent[side] = true
	lease.local[side] = local
	ready := lease.consent[0] && lease.consent[1]
	lease.mu.Unlock()
	s.mu.RUnlock()
	if ready {
		lease.wake()
	}
	return true
}

func candidateKey(candidates []Candidate) string {
	var text strings.Builder
	for _, candidate := range candidates {
		fmt.Fprintf(&text, "%s|%s|%d;", candidate.Kind, candidate.Address, candidate.Port)
	}
	return text.String()
}

// announce sends each side the other's node-observed addresses and self-reported candidates when they changed.
func (s *Server) announce(id [16]byte, lease *datagramLease) bool {
	s.mu.RLock()
	if s.datagrams[id] != lease {
		s.mu.RUnlock()
		return false
	}
	lease.mu.Lock()
	if lease.closed || !lease.assist || !lease.consent[0] || !lease.consent[1] {
		lease.mu.Unlock()
		s.mu.RUnlock()
		return false
	}
	var lists [2][]Candidate
	var keys [2]string
	for side := range lists {
		list := lease.peerCandidates(1 - side)
		key := candidateKey(list)
		if len(list) > 0 && key != lease.announced[side] {
			lists[side], keys[side] = list, key
		}
	}
	h := lease.host
	lease.mu.Unlock()
	s.mu.RUnlock()
	// The notification worker serializes sends and coalesces new mappings. Do
	// not hold either lock over I/O or acknowledge an obsolete registration.
	for side, list := range lists {
		if len(list) == 0 {
			continue
		}
		send := lease.writeViewer
		if side == 1 {
			send = h.send
		}
		if send(Message{Op: "peerCandidates", DatagramID: id[:], Candidates: list}) != nil {
			continue
		}
		s.mu.RLock()
		if s.datagrams[id] == lease && (side == 0 || lease.host == h) {
			lease.mu.Lock()
			lease.announced[side] = keys[side]
			lease.mu.Unlock()
		}
		s.mu.RUnlock()
	}
	return keys[0] != "" || keys[1] != ""
}

func (h *host) send(message Message) error {
	// A new circuit or retained lease can see the host before its first reply.
	select {
	case <-h.registered:
	case <-h.done:
		return net.ErrClosed
	}
	h.writeMu.Lock()
	defer h.writeMu.Unlock()
	h.conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
	return WriteMessage(h.conn, message)
}

func (s *Server) connect(conn net.Conn, message Message, hosts map[string]*host, idle time.Duration, meter *ticketMeter) {
	code := s.circuit(s.lifetime, conn, message, hosts, func() bool {
		conn.SetDeadline(time.Now().Add(s.cfg.HandshakeTimeout))
		if WriteMessage(conn, Message{Op: "ready"}) != nil {
			return false
		}
		conn.SetDeadline(time.Time{})
		return true
	}, func(peer net.Conn) {
		meter.activeChange(1)
		defer meter.activeChange(-1)
		ctx, cancel := context.WithCancel(s.lifetime)
		defer cancel()
		done := make(chan struct{}, 1)
		go func() {
			copyTicket(ctx, peer, conn, idle, meter, 0)
			cancel()
			peer.Close()
			conn.Close()
			done <- struct{}{}
		}()
		copyTicket(ctx, conn, peer, idle, meter, 1)
		cancel()
		peer.Close()
		conn.Close()
		<-done
	})
	if code != "" {
		conn.SetWriteDeadline(time.Now().Add(s.cfg.HandshakeTimeout))
		WriteMessage(conn, Message{Op: "error", Error: code})
	}
}

// Ordinary relay connections and exchange streams share the exact host
// registration, circuit ownership and acceptance handshake.
func (s *Server) circuit(ctx context.Context, conn net.Conn, message Message, hosts map[string]*host, ready func() bool, run func(net.Conn)) string {
	id, err := randomHex()
	if err != nil {
		return ""
	}
	s.mu.Lock()
	h := hosts[message.DeviceID]
	if h == nil || s.restarting {
		s.mu.Unlock()
		return "offline"
	}
	pending := &circuit{host: h, viewer: conn, accepted: make(chan net.Conn), done: make(chan struct{})}
	s.circuits[id] = pending
	s.mu.Unlock()
	defer func() {
		s.mu.Lock()
		delete(s.circuits, id)
		s.notifyUpdateIdleLocked()
		s.mu.Unlock()
		close(pending.done)
	}()
	if h.send(Message{Op: "incoming", CircuitID: id, Bulk: message.Bulk}) != nil {
		return ""
	}
	select {
	case peer := <-pending.accepted:
		defer peer.Close()
		peer.SetDeadline(time.Now().Add(s.cfg.HandshakeTimeout))
		if !ready() || WriteMessage(peer, Message{Op: "ready"}) != nil {
			return ""
		}
		peer.SetDeadline(time.Time{})
		s.mu.Lock()
		pending.active = true
		s.activeTunnels++
		s.mu.Unlock()
		defer func() { s.mu.Lock(); s.activeTunnels--; s.mu.Unlock() }()
		run(peer)
	case <-ctx.Done():
	case <-h.done:
	case <-time.After(s.cfg.TunnelTimeout):
		return "timeout"
	}
	return ""
}

func (s *Server) accept(conn net.Conn, message Message, hosts map[string]*host) {
	s.mu.Lock()
	h := hosts[message.DeviceID]
	pending := s.circuits[message.CircuitID]
	valid := h != nil && pending != nil && !pending.claimed && pending.host == h && len(message.Registration) == 64 &&
		subtle.ConstantTimeCompare([]byte(message.Registration), []byte(h.registration)) == 1
	if valid {
		pending.claimed = true
	}
	s.mu.Unlock()
	if !valid {
		WriteMessage(conn, Message{Op: "error", Error: "expired"})
		return
	}
	select {
	case pending.accepted <- conn:
		// The viewer handler owns writes and pumping until its circuit is settled.
		<-pending.done
	case <-pending.done:
		return
	case <-time.After(s.cfg.TunnelTimeout):
		WriteMessage(conn, Message{Op: "error", Error: "expired"})
	}
}

func (s *Server) openDatagram(conn net.Conn, message Message, hosts map[string]*host, meter *ticketMeter, link *exchangeLink) {
	var id [16]byte
	lease := &datagramLease{link: link, viewer: conn, hostReady: make(chan struct{}), notify: make(chan struct{}, 1), done: make(chan struct{}), meter: meter}
	if _, err := rand.Read(id[:]); err != nil {
		return
	}
	for index := range lease.keys {
		if _, err := rand.Read(lease.keys[index][:]); err != nil {
			return
		}
	}
	s.mu.Lock()
	h := hosts[message.DeviceID]
	if h == nil || s.udpReaders == 0 || s.restarting {
		s.mu.Unlock()
		WriteMessage(conn, Message{Op: "error", Error: "offline"})
		return
	}
	lease.host = h
	lease.assist = message.Assist && h.assist
	s.datagrams[id] = lease
	port := datagramPort(s.udp)
	if port == 0 {
		lease.closed = true
		delete(s.datagrams, id)
		s.mu.Unlock()
		return
	}
	if lease.assist && s.probeReader {
		lease.probePort = datagramPort(s.probeUDP)
	}
	s.mu.Unlock()
	defer func() {
		s.mu.Lock()
		lease.mu.Lock()
		lease.closed = true
		lease.mu.Unlock()
		delete(s.datagrams, id)
		s.notifyUpdateIdleLocked()
		current := lease.host
		s.mu.Unlock()
		close(lease.done)
		current.send(Message{Op: "datagramClosed", DatagramID: id[:]})
	}()
	if h.send(Message{Op: "incomingDatagram", DatagramID: id[:], DatagramKey: lease.keys[1][:], UDPPort: port, ProbeUDPPort: lease.probePort, Assist: lease.assist}) != nil {
		return
	}
	var linkDone <-chan struct{}
	if link != nil {
		linkDone = link.ctx.Done()
	}
	select {
	case <-linkDone:
		return
	case <-lease.hostReady:
	case <-h.done:
		return
	case <-time.After(s.cfg.DatagramReadyTimeout):
		lease.writeViewer(Message{Op: "error", Error: "timeout"})
		return
	}
	if lease.writeViewer(Message{Op: "datagramReady", DatagramID: id[:], DatagramKey: lease.keys[0][:],
		UDPPort: port, ProbeUDPPort: lease.probePort, Assist: lease.assist,
		ServerVersion: NormalizedServerVersion(), Capabilities: s.capabilities()}) != nil {
		return
	}
	meter.activeChange(1)
	defer meter.activeChange(-1)
	if lease.assist {
		go func() {
			for first := true; lease.waitForCandidateUpdate(first); first = false {
				if !s.announce(id, lease) {
					continue
				}
				// Coalesce NAT rebinding bursts into at most one update per second.
				select {
				case <-time.After(time.Second):
				case <-lease.done:
					return
				}
			}
		}()
	}
	for {
		conn.SetReadDeadline(time.Now().Add(s.cfg.IdleTimeout))
		request, err := ReadMessage(conn)
		if err != nil {
			return
		}
		switch {
		case request.Op == "ping":
			if lease.writeViewer(Message{Op: "pong"}) != nil {
				return
			}
		case request.Op == "assist" && lease.assist && bytes.Equal(request.DatagramID, id[:]):
			s.mu.RLock()
			current := lease.host
			s.mu.RUnlock()
			if !s.acceptAssist(current, request.DatagramID, 0, request.Candidates) {
				return
			}
		default:
			return
		}
	}
}

func datagramPort(conn net.PacketConn) int {
	if conn != nil {
		if address, ok := conn.LocalAddr().(*net.UDPAddr); ok && address != nil && address.Port > 0 && address.Port <= 65535 {
			return address.Port
		}
	}
	return 0
}

func normalizeAddrPort(raw netip.AddrPort) netip.AddrPort {
	if !raw.IsValid() || raw.Port() == 0 || raw.Addr().Zone() != "" {
		return netip.AddrPort{}
	}
	ip, ok := normalizeAddress(raw.Addr())
	if !ok {
		return netip.AddrPort{}
	}
	return netip.AddrPortFrom(ip, raw.Port())
}

func observedUDPAddress(address net.Addr) netip.AddrPort {
	udp, ok := address.(*net.UDPAddr)
	if !ok || udp == nil || udp.Zone != "" || udp.Port < 1 || udp.Port > 65535 {
		return netip.AddrPort{}
	}
	return normalizeAddrPort(udp.AddrPort())
}

// Keep one secondary observation per family. A dual-stack client can report
// both an IPv4 port change and a usable IPv6 mapping, in either arrival order.
// Callers hold lease.mu. These observations never select a forwarding address.
func (lease *datagramLease) observeProbe(side byte, observed netip.AddrPort) bool {
	slot := &lease.probeIPv4[side]
	if observed.Addr().Is6() {
		slot = &lease.probeIPv6[side]
	}
	if *slot == observed {
		return false
	}
	*slot = observed
	return true
}

// Called with lease.mu held, just like peerCandidates.
func (lease *datagramLease) probeMappings(side int) (same, other netip.AddrPort) {
	if lease.addresses[side].Addr().Is6() {
		return lease.probeIPv6[side], lease.probeIPv4[side]
	}
	return lease.probeIPv4[side], lease.probeIPv6[side]
}

func (lease *datagramLease) peerCandidates(side int) []Candidate {
	list := make([]Candidate, 0, MaxPeerCandidates)
	primary := lease.addresses[side]
	same, other := lease.probeMappings(side)
	for _, address := range [...]netip.AddrPort{primary, same, other} {
		if candidate, ok := ReflexiveCandidate(address); ok && !slices.Contains(list, candidate) {
			list = append(list, candidate)
		}
	}
	return append(list, lease.local[side][:min(len(lease.local[side]), MaxPeerCandidates-len(list))]...)
}

func (s *Server) serveUDP(conn net.PacketConn) {
	s.serveDatagramSocket(conn, false)
}

func (s *Server) serveProbeUDP(conn net.PacketConn) {
	s.serveDatagramSocket(conn, true)
}

func (s *Server) serveDatagramSocket(conn net.PacketConn, probeOnly bool) {
	defer s.retireDatagramReader(conn, probeOnly)
	var retry time.Duration
	udpConn, isUDPConn := conn.(*net.UDPConn)
	buffer := make([]byte, MaxDatagramPayload+DatagramOverhead+1)
	scratch := make([]byte, 0, MaxDatagramPayload+DatagramOverhead)
	for {
		var (
			n           int
			wireAddress netip.AddrPort
			packetAddr  net.Addr
			err         error
		)
		if isUDPConn {
			n, wireAddress, err = udpConn.ReadFromUDPAddrPort(buffer)
		} else {
			n, packetAddr, err = conn.ReadFrom(buffer)
		}
		if err != nil {
			retry = s.retryDatagramRead(err, retry)
			if retry == 0 {
				return
			}
			continue
		}
		retry = 0
		if probeOnly && s.probeChecks.accept(buffer[:n]) {
			continue
		}
		if !probeOnly && n == len(MainProbeRequest)+MainProbeTokenBytes {
			if !isUDPConn {
				wireAddress = observedUDPAddress(packetAddr)
			}
			if reply := s.probeChecks.mainReply(buffer[:n], wireAddress, time.Now()); reply != nil {
				if isUDPConn {
					packetAddr = net.UDPAddrFromAddrPort(wireAddress)
				}
				if written, err := conn.WriteTo(reply, packetAddr); err != nil || written != len(reply) {
					s.udpWriteErrors.Add(1)
				}
				continue
			}
		}
		var id [16]byte
		var side byte
		if n >= ShortDatagramOverhead && buffer[0]&^2 == shortDatagramMarker {
			copy(id[:], buffer[1:17])
			side = buffer[0] >> 1 & 1
		} else if n < DatagramOverhead || n > MaxDatagramPayload+DatagramOverhead || buffer[4] > 1 || buffer[5] != 0 {
			s.rejected.Add(1)
			continue
		} else {
			copy(id[:], buffer[14:30])
			side = buffer[4]
		}
		s.mu.RLock()
		lease := s.datagrams[id]
		if lease == nil || probeOnly && lease.probePort == 0 {
			s.mu.RUnlock()
			s.rejected.Add(1)
			continue
		}
		s.mu.RUnlock()
		lease.macMu[side].Lock()
		packet, err := decodeDatagram(buffer[:n], lease.mac(side))
		lease.macMu[side].Unlock()
		var observed netip.AddrPort
		if isUDPConn {
			observed = normalizeAddrPort(wireAddress)
		} else {
			observed = observedUDPAddress(packetAddr)
			wireAddress = observed
		}
		if err != nil || !observed.IsValid() {
			s.rejected.Add(1)
			continue
		}
		lease.mu.Lock()
		if lease.closed || lease.link != nil && side == 0 && (packet.Short || !ExchangeSequenceValid(lease.link.epoch.Load(), packet.Sequence)) {
			lease.mu.Unlock()
			s.rejected.Add(1)
			continue
		}
		replay := &lease.replay[side]
		if probeOnly {
			replay = &lease.probeReplay[side]
		}
		if !replay.Accept(packet.Sequence) {
			lease.mu.Unlock()
			s.rejected.Add(1)
			continue
		}
		previous := lease.addresses[side]
		// The replay window also accepts missing, older payloads. Deliver
		// those without rolling back NAT bindings or negotiated wire format.
		// The auxiliary listener has its own sequence space.
		fresh := packet.Sequence == replay.highest
		consented := lease.assist && lease.consent[0] && lease.consent[1]
		// An empty packet on the main port from another family is a second observation.
		// Normal traffic may still rebind the forwarding endpoint to that family.
		alternateFamily := lease.probePort != 0 && previous.IsValid() && observed.Addr().Is4() != previous.Addr().Is4() && len(packet.Payload) == 0
		if probeOnly || alternateFamily {
			changed := fresh && lease.observeProbe(side, observed)
			lease.mu.Unlock()
			if changed && consented {
				lease.wake()
			}
			continue
		}
		shouldWake := fresh && consented && previous != observed
		if fresh {
			if side == 1 && !previous.IsValid() {
				close(lease.hostReady)
			}
			if lease.probePort != 0 && previous.IsValid() && previous != observed {
				lease.observeProbe(side, previous)
			}
			lease.addresses[side] = observed
			// Shards sharing a port may have different reader types. Always
			// replace both representations, including clearing an old PacketConn
			// address on a native rebind. Keep the native fast path allocation-free.
			lease.wireAddresses[side] = wireAddress
			lease.packetAddresses[side] = packetAddr
			// A side that sends short datagrams reads them; one that has not keeps getting QDR1.
			lease.short[side] = packet.Short
		}
		other := byte(1) - side
		hasDestination := lease.addresses[other].IsValid()
		destinationWire := lease.wireAddresses[other]
		destinationPacket := lease.packetAddresses[other]
		if !hasDestination || len(packet.Payload) == 0 || lease.sequences[other] == ^uint64(0) {
			lease.mu.Unlock()
			if shouldWake {
				lease.wake()
			}
			continue
		}
		meter := lease.meter
		link := lease.link
		if link != nil {
			// Avoid blocking the shared UDP reader on an unrelated link's renewal.
			if !link.gate.TryRLock() {
				lease.mu.Unlock()
				continue
			}
			meter = link.meter
			if meter == nil || side == 0 && !ExchangeSequenceValid(link.epoch.Load(), packet.Sequence) || side == 1 && lease.sequences[other] >= maxExchangeSequence {
				link.gate.RUnlock()
				lease.mu.Unlock()
				continue
			}
		}
		if meter != nil && meter.dirs[side] != nil && meter.dirs[side].take(len(packet.Payload)) != 0 {
			s.rateDropped.Add(1)
			if link != nil {
				link.gate.RUnlock()
			}
			lease.mu.Unlock()
			if shouldWake {
				lease.wake()
			}
			continue
		}
		if meter != nil && meter.budget != nil && meter.budget.Take(len(packet.Payload), true) == 0 {
			if link != nil {
				link.gate.RUnlock()
				if int64(len(packet.Payload)) <= meter.ticket.Ceiling {
					link.requestRoom()
				}
			}
			lease.mu.Unlock()
			continue
		}
		// Keep this shared UDP socket independent of a slow viewer's TLS writes.
		ack := link != nil && side == 0 && link.ackReady != nil
		if ack && !link.reserveAck() {
			meter.budget.Finish(len(packet.Payload), 0, side, true, packet.ID, packet.Sequence)
			link.gate.RUnlock()
			lease.mu.Unlock()
			continue
		}
		incomingSeq := packet.Sequence
		meter.reference(1)
		lease.sequences[other]++
		outSeq := lease.sequences[other]
		if link != nil && other == 0 {
			outSeq = ExchangeSequence(link.epoch.Load(), outSeq)
		}
		packet.Short = lease.short[other] && outSeq <= shortDatagramSequence
		lease.mu.Unlock()
		if shouldWake {
			lease.wake()
		}
		packet.Side = other
		packet.Downstream = true
		packet.Sequence = outSeq
		lease.macMu[other].Lock()
		outgoing, err := appendDatagram(scratch, packet, lease.mac(other))
		lease.macMu[other].Unlock()
		success := 0
		if err == nil {
			var written int
			if isUDPConn {
				written, err = udpConn.WriteToUDPAddrPort(outgoing, destinationWire)
			} else {
				if destinationPacket == nil {
					destinationPacket = net.UDPAddrFromAddrPort(destinationWire)
				}
				written, err = conn.WriteTo(outgoing, destinationPacket)
			}
			if err == nil && written == len(outgoing) {
				s.forwarded.Add(uint64(len(packet.Payload)))
				if last, now := s.lastUDPForward.Load(), time.Now().Unix(); now > last {
					s.lastUDPForward.CompareAndSwap(last, now)
				}
				success = len(packet.Payload)
				meter.record(true, len(packet.Payload))
			} else {
				s.udpWriteErrors.Add(1)
			}
		}
		if meter != nil && meter.budget != nil {
			if side == 1 {
				incomingSeq = outSeq
			}
			meter.budget.Finish(len(packet.Payload), success, side, true, packet.ID, incomingSeq)
		}
		meter.reference(-1)
		if ack {
			link.finishAck(incomingSeq, success > 0)
		}
		if link != nil {
			link.gate.RUnlock()
		}
	}
}

type idleReader struct {
	net.Conn
	timeout time.Duration
}

func (r idleReader) Read(data []byte) (int, error) {
	r.SetReadDeadline(time.Now().Add(r.timeout))
	return r.Conn.Read(data)
}

type idleWriter struct {
	net.Conn
	timeout time.Duration
}

func (w idleWriter) Write(data []byte) (int, error) {
	w.SetWriteDeadline(time.Now().Add(w.timeout))
	return w.Conn.Write(data)
}
func copyWithIdleBudget(destination, source net.Conn, timeout time.Duration) {
	io.CopyBuffer(idleWriter{destination, timeout}, idleReader{source, timeout}, make([]byte, 32*1024))
}
