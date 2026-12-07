package relay

import (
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
	err = store.Transaction(ctx, s.DB, func(tx *sql.Tx) error {
		if _, err := tx.ExecContext(ctx, `INSERT INTO relay_nodes(id,name,address,region,cert_sha256,enabled,health_json)
			VALUES(?,?,?,?,?,1,?)`, node.ID, node.Name, node.Address, node.Region, node.CertSHA256, string(raw)); err != nil {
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
	_, err = s.DB.ExecContext(ctx, `UPDATE relay_nodes SET health_json=? WHERE id=? AND address=? AND cert_sha256 IS ? AND enabled=1`,
		string(raw), node.ID, node.Address, node.CertSHA256)
	return health, errors.Join(probeErr, err)
}

func (s *Service) probe(ctx context.Context, node Node) (Health, error) {
	const probeDevice = "00000000-0000-4000-8000-000000000000"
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
		Capabilities: []string{"rate1", "usage1"}}) != nil {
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
	return health, nil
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
