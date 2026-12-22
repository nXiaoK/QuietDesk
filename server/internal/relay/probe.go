package relay

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"

	protocol "quietdesk/relay"

	"quietdesk/account/wire"
	"quietdesk/server/internal/store"
)

var errProbe = errors.New("relay info probe failed")
var ErrInvalidNode = errors.New("invalid relay node configuration")

// Enroll probes an unpublished candidate and inserts it without replacing existing nodes.
// It returns the node's one-time usage key.
func (s *Service) Enroll(ctx context.Context, node Node) (string, error) {
	node, err := normalize(node)
	if err != nil || node.CertSHA256 == nil {
		return "", ErrInvalidNode
	}
	if node.ManagementProxy != nil {
		proxy, err := protocol.NormalizeManagementProxy(*node.ManagementProxy)
		if err != nil {
			return "", err
		}
		node.ManagementProxy = &proxy
	}
	health, err := s.probe(ctx, node)
	if err != nil {
		return "", err
	}
	health.CheckedAt = s.Ring.Clock.Now().Unix()
	raw, err := json.Marshal(health)
	if err != nil {
		return "", err
	}
	var usageKey string
	err = s.changeNode(ctx, node.ID, func(tx *sql.Tx) error {
		if _, err := tx.ExecContext(ctx, `INSERT INTO relay_nodes(id,name,address,region,cert_sha256,enabled,health_json,management_proxy)
			VALUES(?,?,?,?,?,1,?,?)`, node.ID, node.Name, node.Address, node.Region, node.CertSHA256, string(raw), node.ManagementProxy); err != nil {
			return err
		}
		usageKey, err = s.provisionUsage(ctx, tx, node.ID)
		return err
	})
	return usageKey, err
}

// NewNodeID returns a random identifier for a node whose operator did not choose one.
func NewNodeID() (string, error) {
	const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789"
	id := make([]byte, 11)
	if _, err := rand.Read(id); err != nil {
		return "", err
	}
	id[0] = 'r'
	for i := 1; i < len(id); i++ {
		id[i] = alphabet[int(id[i])%len(alphabet)]
	}
	return string(id), nil
}

func verifyPinnedLeaf(leaf *x509.Certificate, pin []byte, host string, now time.Time) error {
	actual := sha256.Sum256(leaf.Raw)
	if subtle.ConstantTimeCompare(actual[:], pin) != 1 {
		return errProbe
	}
	roots := x509.NewCertPool()
	roots.AddCert(leaf)
	if _, err := leaf.Verify(x509.VerifyOptions{Roots: roots, DNSName: host, CurrentTime: now,
		KeyUsages: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}); err != nil {
		return errProbe
	}
	return nil
}

func normalize(node Node) (Node, error) {
	node.Name, node.Region = strings.TrimSpace(node.Name), strings.TrimSpace(node.Region)
	if !wire.ValidRelayNodeID(node.ID) || !wire.ValidDeviceName(node.Name) || len(node.Region) > 64 ||
		strings.ContainsFunc(node.Region, unicode.IsControl) {
		return Node{}, ErrInvalidNode
	}
	endpoint, err := url.Parse(node.Address)
	if err != nil || endpoint.Scheme != "tls" || endpoint.User != nil || endpoint.Hostname() == "" ||
		endpoint.Path != "" || endpoint.RawQuery != "" || endpoint.ForceQuery || endpoint.Fragment != "" || len(node.Address) > 512 {
		return Node{}, ErrInvalidNode
	}
	if port, err := strconv.ParseUint(endpoint.Port(), 10, 16); err != nil || port == 0 {
		return Node{}, ErrInvalidNode
	}
	if node.CertSHA256 != nil {
		pin, err := hex.DecodeString(*node.CertSHA256)
		if err != nil || len(pin) != sha256.Size {
			return Node{}, ErrInvalidNode
		}
		canonical := hex.EncodeToString(pin)
		node.CertSHA256 = &canonical
	}
	return node, nil
}

func (s *Service) Check(ctx context.Context, id string) (Health, error) {
	node, err := readNode(s.DB.QueryRowContext(ctx, `SELECT `+nodeFields+` FROM relay_nodes WHERE id=? AND enabled=1`, id))
	if err != nil {
		return Health{}, err
	}
	health, probeErr := s.probe(ctx, node)
	health.CheckedAt = s.Ring.Clock.Now().Unix()
	raw, err := json.Marshal(health)
	if err != nil {
		return Health{}, err
	}
	err = s.changeNode(ctx, id, func(tx *sql.Tx) error {
		_, err := tx.ExecContext(ctx, `UPDATE relay_nodes SET health_json=? WHERE id=? AND address=? AND cert_sha256 IS ? AND enabled=1`,
			string(raw), node.ID, node.Address, node.CertSHA256)
		return err
	})
	return health, errors.Join(probeErr, err)
}

func (s *Service) probe(ctx context.Context, node Node) (Health, error) {
	const probeDevice = protocol.HealthProbeDevice
	var ticket wire.RelayTicketResponse
	var signer string
	err := store.Transaction(ctx, s.DB, func(tx *sql.Tx) error {
		var err error
		ticket, signer, err = s.issue(ctx, tx, node, wire.TicketViewer, probeDevice, probeDevice)
		return err
	})
	if err != nil {
		return Health{}, err
	}
	endpoint, _ := url.Parse(node.Address)
	config := &tls.Config{ServerName: endpoint.Hostname(), MinVersion: tls.VersionTLS12, Time: s.Ring.Clock.Now}
	if node.CertSHA256 != nil {
		pin, _ := hex.DecodeString(*node.CertSHA256)
		config.InsecureSkipVerify = true
		config.VerifyConnection = func(connection tls.ConnectionState) error {
			if len(connection.PeerCertificates) == 0 {
				return errProbe
			}
			return verifyPinnedLeaf(connection.PeerCertificates[0], pin, config.ServerName, s.Ring.Clock.Now())
		}
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	dialer := tls.Dialer{NetDialer: &net.Dialer{}, Config: config}
	connection, err := dialer.DialContext(ctx, "tcp", endpoint.Host)
	if err != nil {
		return Health{}, errProbe
	}
	defer connection.Close()
	deadline, _ := ctx.Deadline()
	if connection.SetDeadline(deadline) != nil || protocol.WriteMessage(connection, protocol.Message{Op: "info", Ticket: &ticket.Ticket,
		Capabilities: []string{"rate1", "usage1", "probeCheck1", protocol.MainProbeCapability}}) != nil {
		return Health{}, errProbe
	}
	info, err := protocol.ReadMessage(connection)
	if err != nil || info.Op != "nodeInfo" || len(info.ServerVersion) > 64 || strings.ContainsFunc(info.ServerVersion, unicode.IsControl) || len(info.Capabilities) > 32 {
		return Health{}, errProbe
	}
	for _, capability := range info.Capabilities {
		if len(capability) > 64 || capability == "" || strings.ContainsFunc(capability, unicode.IsControl) {
			return Health{}, errProbe
		}
	}
	health := Health{Version: info.ServerVersion, Ticket: slices.Contains(info.Capabilities, "ticket"), UDP: slices.Contains(info.Capabilities, "udp"),
		Info: true, Capabilities: info.Capabilities}
	if !health.Ticket {
		return health, errProbe
	}
	health.SignerKID = signer
	// Both challenges expire together. Only the auxiliary check reads TLS.
	var checks sync.WaitGroup
	peer, _ := connection.RemoteAddr().(*net.TCPAddr)
	checks.Go(func() {
		health.MainUDPPort, health.MainUDPState = checkMainUDP(ctx, peer, info)
	})
	health.ProbeUDPPort, health.ProbeUDPState = checkAuxiliaryUDP(ctx, connection, info)
	checks.Wait()
	return health, nil
}

// Check a small round trip to the verified TLS endpoint's public UDP port.
// Neither a successful reply nor a timeout determines a device's media route.
func checkMainUDP(ctx context.Context, peer *net.TCPAddr, info protocol.Message) (int, string) {
	if peer == nil || peer.Port < 1 || peer.Port > 65535 || peer.IP.To16() == nil {
		return 0, "unavailable"
	}
	port := peer.Port
	if !slices.Contains(info.Capabilities, "udp") {
		return port, "disabled"
	}
	if !slices.Contains(info.Capabilities, protocol.MainProbeCapability) {
		return port, "unsupported"
	}
	const token = protocol.MainProbeTokenBytes
	if len(info.MainProbe) != protocol.MainProbeAttempts*2*token || ctx.Err() != nil {
		return port, "unverified"
	}
	udp, err := net.DialUDP("udp", nil, &net.UDPAddr{IP: peer.IP, Zone: peer.Zone, Port: port})
	if err != nil {
		return port, "unverified"
	}
	defer udp.Close()
	stop := context.AfterFunc(ctx, func() { _ = udp.Close() })
	defer stop()
	start := time.Now()
	var reply [len(protocol.MainProbeReply) + token + 1]byte
	for i := range protocol.MainProbeAttempts {
		deadline := start.Add(950 * time.Millisecond)
		if i == 0 {
			deadline = start.Add(250 * time.Millisecond)
		}
		if err := udp.SetDeadline(deadline); err != nil {
			break
		}
		offset := 2 * i * token
		request := append([]byte(protocol.MainProbeRequest), info.MainProbe[offset:offset+token]...)
		if n, err := udp.Write(request); err != nil || n != len(request) {
			continue
		}
		for range 4 {
			n, err := udp.Read(reply[:])
			if err != nil {
				break
			}
			if n != len(reply)-1 || string(reply[:len(protocol.MainProbeReply)]) != protocol.MainProbeReply {
				continue
			}
			// The first answer may arrive during the second interval.
			for j := 0; j <= i; j++ {
				answer := (2*j + 1) * token
				if bytes.Equal(reply[len(protocol.MainProbeReply):n], info.MainProbe[answer:answer+token]) {
					return port, "confirmed"
				}
			}
		}
	}
	if ctx.Err() != nil {
		return port, "unverified"
	}
	return port, "unconfirmed"
}

// Use only the verified TLS peer and the same port increment as the clients.
// Auxiliary UDP is diagnostic. Losing it must not unpublish a healthy relay.
func checkAuxiliaryUDP(ctx context.Context, connection net.Conn, info protocol.Message) (int, string) {
	peer, ok := connection.RemoteAddr().(*net.TCPAddr)
	if !ok || peer.Port < 1 || peer.Port >= 65535 {
		return 0, "unavailable"
	}
	port := peer.Port + 1
	if !slices.Contains(info.Capabilities, "dualProbe") {
		return port, "unsupported"
	}
	if !slices.Contains(info.Capabilities, "probeCheck1") || len(info.ProbeNonce) != 16 {
		return port, "unverified"
	}
	deadline := time.Now().Add(950 * time.Millisecond)
	if limit, ok := ctx.Deadline(); ok && limit.Before(deadline) {
		deadline = limit
	}
	if ctx.Err() != nil || connection.SetReadDeadline(deadline) != nil {
		return port, "unverified"
	}
	udp, err := net.DialUDP("udp", nil, &net.UDPAddr{IP: peer.IP, Zone: peer.Zone, Port: port})
	if err != nil {
		return port, "unverified"
	}
	defer udp.Close()
	packet := append([]byte(protocol.ProbeCheckPrefix), info.ProbeNonce...)
	if udp.SetWriteDeadline(deadline) != nil {
		return port, "unverified"
	}
	if _, err := udp.Write(packet); err != nil {
		return port, "unverified"
	}
	// A single lost datagram should not produce a warning. Do not restart a
	// partially-read TLS frame on timeout.
	retry := time.AfterFunc(250*time.Millisecond, func() { _, _ = udp.Write(packet) })
	defer retry.Stop()
	ack, err := protocol.ReadMessage(connection)
	if err != nil || ack.Op != "probeReceived" || !bytes.Equal(ack.ProbeNonce, info.ProbeNonce) {
		return port, "unconfirmed"
	}
	return port, "confirmed"
}

func (s *Service) Run(ctx context.Context) {
	ticker := time.NewTicker(healthInterval)
	defer ticker.Stop()
	for {
		if nodes, err := s.List(ctx); err == nil {
			checkNodes(ctx, nodes, func(ctx context.Context, id string) { _, _ = s.Check(ctx, id) })
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

func checkNodes(ctx context.Context, nodes []Node, check func(context.Context, string)) {
	const parallelProbes = 8
	permits := make(chan struct{}, parallelProbes)
	var active sync.WaitGroup
	defer active.Wait()
	for _, node := range nodes {
		if !node.Enabled {
			continue
		}
		select {
		case permits <- struct{}{}:
			active.Go(func() {
				defer func() { <-permits }()
				check(ctx, node.ID)
			})
		case <-ctx.Done():
			return
		}
	}
}
