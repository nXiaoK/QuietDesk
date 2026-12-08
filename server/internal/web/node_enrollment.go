package web

import (
	"context"
	"crypto/x509"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"time"

	"quietdesk/account/wire"
	"quietdesk/server/deploy"
	"quietdesk/server/internal/audit"
	"quietdesk/server/internal/auth"
	"quietdesk/server/internal/config"
	"quietdesk/server/internal/headscale"
	"quietdesk/server/internal/lines"
	"quietdesk/server/internal/relay"
	"quietdesk/server/internal/store"
)

const nodeEnrollmentTTL = 15 * time.Minute
const validNodeEnrollment = `digest=? AND kind=? AND expires_at>? AND issuer IN
	(SELECT id FROM accounts WHERE role='superadmin' AND status='active')`

type nodeEnrollment struct {
	Kind, ID, Name, Address, Issuer string
	Migrate                         bool
}

func nodeEnrollmentInput(kind, id, name, address string) (nodeEnrollment, bool) {
	item := nodeEnrollment{Kind: kind, ID: id, Name: name, Address: address}
	if !wire.ValidDeviceName(name) || len(address) > 512 {
		return item, false
	}
	switch kind {
	case "headscale":
		item.ID = address
		return item, wire.ValidServerURL(address, false)
	case "relay":
		endpoint, err := url.Parse(address)
		if err != nil || endpoint.Scheme != "tls" || endpoint.User != nil || endpoint.Path != "" ||
			endpoint.ForceQuery || endpoint.RawQuery != "" || strings.Contains(address, "#") {
			return item, false
		}
		port, portErr := strconv.ParseUint(endpoint.Port(), 10, 16)
		// An empty ID is replaced with a generated one when the ticket is minted.
		return item, (id == "" || wire.ValidRelayNodeID(id)) && validRelayHost(endpoint.Hostname()) && portErr == nil && port != 0
	default:
		return item, false
	}
}

// validRelayHost accepts an IP literal or a lowercase DNS name; the installer receives it as a shell argument.
func validRelayHost(host string) bool {
	if ip, err := netip.ParseAddr(host); err == nil {
		return ip.Zone() == ""
	}
	labels := strings.Split(host, ".")
	if len(host) > 253 || len(labels) < 2 {
		return false
	}
	for _, label := range labels {
		if label == "" || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' ||
			strings.ContainsFunc(label, func(r rune) bool { return (r < 'a' || r > 'z') && (r < '0' || r > '9') && r != '-' }) {
			return false
		}
	}
	// A numeric last label would be an IPv4 literal that failed to parse.
	last := labels[len(labels)-1]
	return last[0] < '0' || last[0] > '9'
}

func (w *Web) nodeEnrollmentOrigin(ctx context.Context) (string, error) {
	settings, err := config.Read(ctx, w.DB)
	if err != nil {
		return "", err
	}
	origin := settings.Origin(w.PublicURL)
	if !wire.ValidServerURL(origin, false) {
		return "", errors.New("HTTPS admin origin required")
	}
	return origin, nil
}

func (w *Web) mintNodeEnrollment(response http.ResponseWriter, request *http.Request, session *Session) {
	ctx := request.Context()
	item, ok := nodeEnrollmentInput(request.PathValue("kind"), collected(request, "id"), collected(request, "name"), collected(request, "address"))
	if !ok {
		http.Error(response, "Invalid node enrollment settings", http.StatusBadRequest)
		return
	}
	if request.PostForm.Has("migrate") {
		if request.PostForm.Get("migrate") != "1" || item.Kind != "relay" || item.ID == "" {
			http.Error(response, "Migration requires an existing relay ID and address", http.StatusBadRequest)
			return
		}
		saved, err := w.Relay.Get(ctx, item.ID)
		if err != nil && !errors.Is(err, sql.ErrNoRows) {
			http.Error(response, "Cannot check relay registration", http.StatusServiceUnavailable)
			return
		}
		if err != nil || saved.Address != item.Address {
			http.Error(response, "Relay ID and address must match the existing registration", http.StatusBadRequest)
			return
		}
		item.Name, item.Migrate = saved.Name, true
	}
	origin, err := w.nodeEnrollmentOrigin(ctx)
	if err != nil {
		http.Error(response, "Configure a trusted HTTPS admin URL first", http.StatusServiceUnavailable)
		return
	}
	token, err := auth.RandomToken()
	if err == nil && item.Kind == "relay" && item.ID == "" {
		item.ID, err = relay.NewNodeID()
	}
	if err != nil {
		http.Error(response, "Cannot issue enrollment ticket", http.StatusServiceUnavailable)
		return
	}
	digest, _ := auth.TokenDigest(token)
	now := w.Clock.Now()
	expires := now.Add(nodeEnrollmentTTL).Unix()
	err = store.Transaction(ctx, w.DB, func(tx *sql.Tx) error {
		if _, err := tx.ExecContext(ctx, "DELETE FROM docker_node_enrollments WHERE expires_at<=?", now.Unix()); err != nil {
			return err
		}
		if _, err := tx.ExecContext(ctx, `INSERT INTO docker_node_enrollments(digest,kind,issuer,node_id,name,address,expires_at,migrate)
			VALUES(?,?,?,?,?,?,?,?)`, digest, item.Kind, session.Account.ID, item.ID, item.Name, item.Address, expires, item.Migrate); err != nil {
			return err
		}
		return w.record(ctx, tx, session, request, "node.enrollment.mint", item.ID)
	})
	if err != nil {
		http.Error(response, "Cannot issue enrollment ticket", http.StatusServiceUnavailable)
		return
	}
	response.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(response).Encode(map[string]any{"ticket": token, "origin": origin, "expiresAt": expires,
		"command": item.command(origin, token, w.Relay.ServerID)})
}

func (item nodeEnrollment) command(origin, token, issuer string) string {
	quote := func(arg string) string { return "'" + strings.ReplaceAll(arg, "'", "'\\''") + "'" }
	args := []string{item.Kind, origin, item.Address}
	if item.Kind == "relay" {
		endpoint, _ := url.Parse(item.Address)
		args = append(args, item.ID, issuer, endpoint.Hostname(), endpoint.Port())
	}
	for i := range args {
		args[i] = quote(args[i])
	}
	if item.Migrate {
		args = append(args, "--migrate")
	}
	return `(set +x; umask 077; f=$(mktemp) && trap 'rm -f "$f"' 0 && curl -q -fsS --proto '=https' --tlsv1.2 --max-time 30 -o "$f" ` +
		quote(origin+"/node-enrollment/install.sh") + ` && printf '%s\n' ` + quote(token) + ` | sh "$f" ` + strings.Join(args, " ") + ")"
}

func (w *Web) nodeInstaller(response http.ResponseWriter, _ *http.Request) {
	nodeAsset(response, deploy.NodeInstaller)
}

// The relay needs the image before it can start and redeem its enrollment.
// Keeping the ticket here allows retrying a partial transfer until enrollment or expiry.
func (w *Web) nodeRelayImage(response http.ResponseWriter, request *http.Request) {
	if w.PublicLimit != nil && w.PublicLimit(request) != nil {
		http.Error(response, "Too many requests", http.StatusTooManyRequests)
		return
	}
	request.Body = http.MaxBytesReader(response, request.Body, 4096)
	if !w.HTTPS(request) || request.ParseForm() != nil {
		http.Error(response, "Enrollment requires HTTPS and form data", http.StatusBadRequest)
		return
	}
	arch := request.PathValue("arch")
	if arch != "amd64" && arch != "arm64" {
		http.NotFound(response, request)
		return
	}
	digest, err := auth.TokenDigest(request.PostForm.Get("ticket"))
	if err != nil {
		http.Error(response, "Invalid relay enrollment ticket", http.StatusForbidden)
		return
	}
	var valid bool
	err = w.DB.QueryRowContext(request.Context(), `SELECT EXISTS(
		SELECT 1 FROM docker_node_enrollments WHERE `+validNodeEnrollment+`
		AND (migrate=0 OR EXISTS(SELECT 1 FROM relay_nodes r
			WHERE r.id=docker_node_enrollments.node_id AND r.address=docker_node_enrollments.address)))`,
		digest, "relay", w.Clock.Now().Unix()).Scan(&valid)
	if err != nil {
		http.Error(response, "Cannot check relay enrollment", http.StatusServiceUnavailable)
		return
	}
	if !valid {
		http.Error(response, "Invalid relay enrollment ticket", http.StatusForbidden)
		return
	}
	if w.Relay.Updates == nil {
		http.Error(response, "Relay image is unavailable", http.StatusServiceUnavailable)
		return
	}
	image, size, digestHex, err := w.Relay.Updates.OpenBootstrapImage(arch)
	if err != nil {
		http.Error(response, "Verified relay image is unavailable", http.StatusServiceUnavailable)
		return
	}
	defer image.Close()
	response.Header().Set("X-QuietDesk-SHA256", digestHex)
	serveCachedRelayFile(response, image, size)
}

func (w *Web) nodeHeadscaleConfig(response http.ResponseWriter, _ *http.Request) {
	nodeAsset(response, deploy.HeadscaleConfig)
}

func (w *Web) nodeRelayKeys(response http.ResponseWriter, request *http.Request) {
	if w.PublicLimit != nil && w.PublicLimit(request) != nil {
		http.Error(response, "Too many requests", http.StatusTooManyRequests)
		return
	}
	keys, err := w.Relay.TicketKeys(request.Context())
	if err != nil || len(keys) == 0 {
		http.Error(response, "Relay public keys are unavailable", http.StatusServiceUnavailable)
		return
	}
	var content strings.Builder
	for _, key := range keys {
		fmt.Fprintf(&content, "%s %s\n", key.KID, key.Pub)
	}
	nodeAsset(response, content.String())
}

func nodeAsset(response http.ResponseWriter, content string) {
	response.Header().Set("Content-Type", "text/plain; charset=utf-8")
	_, _ = response.Write([]byte(content))
}

func (w *Web) claimNodeEnrollment(ctx context.Context, request *http.Request, digest []byte, kind string) (nodeEnrollment, error) {
	var item nodeEnrollment
	item.Kind = kind
	err := store.Transaction(ctx, w.DB, func(tx *sql.Tx) error {
		err := tx.QueryRowContext(ctx, `DELETE FROM docker_node_enrollments
			WHERE `+validNodeEnrollment+` AND migrate=0 RETURNING issuer,node_id,name,address`,
			digest, kind, w.Clock.Now().Unix()).Scan(&item.Issuer, &item.ID, &item.Name, &item.Address)
		if err != nil {
			return err
		}
		return w.audit.Write(ctx, tx, audit.Entry{ActorKind: "admin", ActorID: item.Issuer,
			Action: "node.enrollment.redeem", Target: item.ID, IP: w.ClientIP(request)})
	})
	return item, err
}

func (w *Web) redeemNodeEnrollment(response http.ResponseWriter, request *http.Request) {
	if w.PublicLimit != nil && w.PublicLimit(request) != nil {
		http.Error(response, "Too many enrollment attempts", http.StatusTooManyRequests)
		return
	}
	request.Body = http.MaxBytesReader(response, request.Body, 4096)
	if !w.HTTPS(request) || request.ParseForm() != nil {
		http.Error(response, "Enrollment requires HTTPS and form data", http.StatusBadRequest)
		return
	}
	kind := request.PostForm.Get("kind")
	digest, err := auth.TokenDigest(request.PostForm.Get("ticket"))
	credential := strings.TrimSpace(request.PostForm.Get("credential"))
	if err != nil || (kind != "headscale" && kind != "relay") || credential == "" || len(credential) > 512 {
		http.Error(response, "Invalid enrollment request", http.StatusBadRequest)
		return
	}
	ctx, cancel := context.WithTimeout(request.Context(), 35*time.Second)
	defer cancel()
	item, err := w.claimNodeEnrollment(ctx, request, digest, kind)
	if errors.Is(err, sql.ErrNoRows) {
		http.Error(response, "Enrollment ticket is invalid, expired or used", http.StatusForbidden)
		return
	}
	if err != nil {
		http.Error(response, "Cannot redeem enrollment ticket", http.StatusServiceUnavailable)
		return
	}
	var usageKey string
	if item.Kind == "headscale" {
		cfg := defaultInstance()
		expiry := w.Clock.Now().Add(89 * 24 * time.Hour).Unix()
		cfg.Name, cfg.ControlURL, cfg.APIKey, cfg.APIKeyExpiresAt = item.Name, item.Address, credential, &expiry
		_, err = w.Lines.UpsertInstance(ctx, cfg, false)
	} else {
		usageKey, err = w.Relay.Enroll(ctx, relay.Node{ID: item.ID, Name: item.Name, Address: item.Address, CertSHA256: &credential})
	}
	outcome := "success"
	var detail map[string]any
	var reason string
	if err != nil {
		outcome = "failed"
		reason = nodeEnrollmentFailure(item.Kind, err)
		detail = map[string]any{"reason": reason}
		w.Logger.Warn("node enrollment failed", "kind", item.Kind, "reason", reason)
	}
	auditCtx, stopAudit := context.WithTimeout(context.WithoutCancel(ctx), 3*time.Second)
	defer stopAudit()
	if auditErr := w.audit.Write(auditCtx, w.DB, audit.Entry{ActorKind: "admin", ActorID: item.Issuer,
		Action: "node.enrollment.result", Target: item.ID, IP: w.ClientIP(request), Outcome: outcome, Detail: detail}); auditErr != nil {
		w.Logger.Error("cannot record node enrollment outcome")
	}
	if err != nil {
		response.Header().Set("X-QuietDesk-Enrollment-Reason", reason)
		http.Error(response, "Node did not pass enrollment: "+reason, http.StatusBadGateway)
		return
	}
	if usageKey == "" {
		response.WriteHeader(http.StatusNoContent)
		return
	}
	// The relay installer stores this one-time key so the node can report usage.
	response.Header().Set("Cache-Control", "no-store")
	nodeAsset(response, usageKey+"\n")
}

func nodeEnrollmentFailure(kind string, err error) string {
	if kind == "relay" {
		if errors.Is(err, relay.ErrInvalidNode) {
			return "relay_configuration_invalid"
		}
		return "relay_probe_or_registration_failed"
	}
	var status *headscale.ResponseError
	var unknownCA x509.UnknownAuthorityError
	var hostname x509.HostnameError
	var certificate x509.CertificateInvalidError
	var transport *url.Error
	var network net.Error
	switch {
	case errors.Is(err, lines.ErrManagementOrigin):
		return "headscale_already_registered"
	case errors.Is(err, lines.ErrPolicyConfirmation):
		return "headscale_existing_policy_requires_confirmation"
	case errors.Is(err, lines.ErrPolicyMode):
		return "headscale_requires_database_policy"
	case errors.Is(err, lines.ErrUnsupportedVersion):
		return "headscale_unsupported_version"
	case errors.Is(err, lines.ErrManagementKey):
		return "headscale_management_key_unreadable"
	case errors.As(err, &status):
		switch status.Operation {
		case "/version":
			return fmt.Sprintf("headscale_version_http_%d", status.Status)
		case "/api/v1/node":
			return fmt.Sprintf("headscale_node_api_http_%d", status.Status)
		case "/api/v1/policy":
			return fmt.Sprintf("headscale_policy_api_http_%d", status.Status)
		}
		return "headscale_unexpected_http_response"
	case errors.Is(err, context.DeadlineExceeded), errors.As(err, &network) && network.Timeout():
		return "headscale_timeout"
	case errors.As(err, &unknownCA):
		return "headscale_tls_unknown_ca"
	case errors.As(err, &hostname):
		return "headscale_tls_name_mismatch"
	case errors.As(err, &certificate):
		return "headscale_tls_invalid_certificate"
	case errors.As(err, &transport):
		return "headscale_connection_failed"
	default:
		return "headscale_registration_failed"
	}
}
