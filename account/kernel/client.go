package kernel

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"strings"
	"sync/atomic"
	"time"

	"quietdesk/account/wire"
)

const maxReplyBytes = 4 * 1024 * 1024

type serviceError struct {
	reply wire.ErrorResponse
}

func (e *serviceError) Error() string { return string(e.reply.Error.Code) }

func serviceCode(err error) wire.ErrorCode {
	var api *serviceError
	if errors.As(err, &api) {
		return api.reply.Error.Code
	}
	return ""
}

type pinCandidate struct{ fingerprint string }

func (errorCandidate pinCandidate) Error() string {
	return "account server certificate needs confirmation"
}

var errPinMismatch = errors.New("account server leaf fingerprint changed")

type apiClient struct {
	origin               string
	hostname             string
	requireOutboundProxy bool
	fingerprint          string
	wallClock            Clock
	random               io.Reader
	http                 *http.Client
	transport            *http.Transport
	offset               atomic.Int64
	reachable            atomic.Bool
	onReachable          func(*apiClient)
}

func newAPIClient(origin, fingerprint string, source *http.Transport, c Clock, random io.Reader, offset time.Duration) *apiClient {
	if source == nil {
		source = http.DefaultTransport.(*http.Transport)
	}
	transport := source.Clone()
	config := &tls.Config{MinVersion: tls.VersionTLS12}
	if transport.TLSClientConfig != nil {
		config = transport.TLSClientConfig.Clone()
		config.MinVersion = max(tls.VersionTLS12, config.MinVersion)
	}
	server, _ := url.Parse(origin)
	host := server.Hostname()
	config.ServerName = host
	config.Time = c.Now
	config.InsecureSkipVerify = fingerprint != ""
	if fingerprint != "" {
		expected, _ := hex.DecodeString(fingerprint)
		config.VerifyPeerCertificate = nil
		config.VerifyConnection = func(state tls.ConnectionState) error {
			if len(state.PeerCertificates) == 0 {
				return errPinMismatch
			}
			leaf := state.PeerCertificates[0]
			digest := sha256.Sum256(leaf.Raw)
			if subtle.ConstantTimeCompare(expected, digest[:]) != 1 {
				return errPinMismatch
			}
			return verifyLeaf(leaf, host, c.Now())
		}
	}
	transport.TLSClientConfig = config
	client := &apiClient{origin: origin, hostname: host, fingerprint: fingerprint, wallClock: c, random: random,
		transport: transport, http: &http.Client{Transport: transport,
			CheckRedirect: func(_ *http.Request, _ []*http.Request) error { return http.ErrUseLastResponse }}}
	client.offset.Store(int64(offset))
	return client
}

func verifyLeaf(certificate *x509.Certificate, host string, now time.Time) error {
	roots := x509.NewCertPool()
	roots.AddCert(certificate)
	_, err := certificate.Verify(x509.VerifyOptions{Roots: roots, DNSName: host,
		CurrentTime: now, KeyUsages: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}})
	return err
}

func normalizeFingerprint(value string) (string, error) {
	value = strings.ToLower(strings.TrimSpace(value))
	if value == "" {
		return "", nil
	}
	digest, err := hex.DecodeString(value)
	if err != nil || len(digest) != sha256.Size {
		return "", ErrInvalid
	}
	return value, nil
}

func (c *apiClient) now() time.Time {
	return c.wallClock.Now().Add(c.clockOffset())
}

func (c *apiClient) clockOffset() time.Duration { return time.Duration(c.offset.Load()) }

func (c *apiClient) updateTime(server time.Time) {
	if !server.IsZero() {
		c.offset.Store(int64(server.Sub(c.wallClock.Now())))
	}
}

func (c *apiClient) live(ctx context.Context, reachable bool) {
	if ctx.Err() == nil && c.reachable.Swap(reachable) != reachable && c.onReachable != nil {
		c.onReachable(c)
	}
}

func (c *apiClient) classifyTransport(err error) error {
	if errors.Is(err, errPinMismatch) {
		return Error{"network", "服务器证书指纹已改变，请核对服务器配置"}
	}
	var verification *tls.CertificateVerificationError
	if errors.As(err, &verification) {
		var authority x509.UnknownAuthorityError
		if c.origin != OfficialOrigin && c.fingerprint == "" && errors.As(verification.Err, &authority) && len(verification.UnverifiedCertificates) != 0 {
			leaf := verification.UnverifiedCertificates[0]
			if verifyLeaf(leaf, c.hostname, c.wallClock.Now()) == nil {
				digest := sha256.Sum256(leaf.Raw)
				return pinCandidate{hex.EncodeToString(digest[:])}
			}
		}
		return Error{"network", "无法验证账号服务器证书"}
	}
	if c.requireOutboundProxy {
		switch {
		case errors.Is(err, errProxyAuth):
			return Error{"network", "账号代理要求认证（HTTP 407），请检查代理用户名和密码"}
		case errors.Is(err, errProxyEndpoint):
			return Error{"network", "无法连接账号代理，请检查代理地址、端口和网络"}
		default:
			return Error{"network", "账号代理隧道失败，请检查代理类型、认证、远端 DNS 和目标访问规则"}
		}
	}
	return ErrNetwork
}

func (c *apiClient) request(ctx context.Context, method, path string, body any, id *identity, output any) (int, error) {
	if c.requireOutboundProxy && !strings.HasPrefix(c.origin, "https://") {
		return 0, Error{"network", "账号必经代理要求 HTTPS 服务器地址"}
	}
	var payload []byte
	if body != nil {
		var err error
		payload, err = json.Marshal(body)
		if err != nil {
			return 0, err
		}
		defer clear(payload)
	}
	var key ed25519.PrivateKey
	if id != nil {
		key = id.privateKey()
		defer clear(key)
	}
	budget := 10 * time.Second
	if strings.HasPrefix(path, "/events?") {
		budget = 34 * time.Second
	}
	for attempt := range 2 {
		endpoint := c.origin + wire.APIPrefix + path
		requestCtx, cancel := context.WithTimeout(ctx, budget)
		req, err := http.NewRequestWithContext(requestCtx, method, endpoint, bytes.NewReader(payload))
		if err != nil {
			cancel()
			return 0, err
		}
		if body != nil {
			req.Header.Set("Content-Type", "application/json")
		}
		if id != nil {
			headers, err := wire.SignRequestWithEntropy(method, req.URL.RequestURI(), id.UUID, payload, key, c.now(), c.random)
			if err != nil {
				cancel()
				return 0, err
			}
			headers.Set(req.Header)
		}
		resp, err := c.http.Do(req)
		if err != nil {
			cancel()
			if ctx.Err() != nil {
				return 0, ctx.Err()
			}
			c.live(ctx, false)
			return 0, c.classifyTransport(err)
		}
		responseBytes, err := io.ReadAll(io.LimitReader(resp.Body, maxReplyBytes+1))
		_ = resp.Body.Close()
		cancel()
		if err != nil || len(responseBytes) > maxReplyBytes {
			clear(responseBytes)
			c.live(ctx, false)
			if ctx.Err() != nil {
				return 0, ctx.Err()
			}
			return 0, ErrNetwork
		}
		if ctx.Err() != nil {
			clear(responseBytes)
			return resp.StatusCode, ctx.Err()
		}
		date, _ := http.ParseTime(resp.Header.Get("Date"))
		if resp.StatusCode >= 200 && resp.StatusCode < 300 {
			c.live(ctx, true)
			c.updateTime(date)
			if output != nil && json.Unmarshal(responseBytes, output) != nil {
				clear(responseBytes)
				return resp.StatusCode, ErrInternal
			}
			clear(responseBytes)
			return resp.StatusCode, nil
		}
		var failure wire.ErrorResponse
		valid := json.Unmarshal(responseBytes, &failure) == nil && failure.Error.Code != "" && failure.Error.Message != ""
		clear(responseBytes)
		if !valid {
			c.live(ctx, false)
			return resp.StatusCode, ErrNetwork
		}
		c.live(ctx, true)
		if failure.ServerTime != nil && *failure.ServerTime > 0 {
			c.updateTime(time.Unix(*failure.ServerTime, 0))
		} else {
			c.updateTime(date)
		}
		if attempt == 0 && id != nil && failure.Error.Code == wire.CodeClockSkew && failure.ServerTime != nil && *failure.ServerTime > 0 {
			continue
		}
		return resp.StatusCode, &serviceError{failure}
	}
	return 0, ErrInternal
}

func (c *apiClient) info(ctx context.Context, allowLoopback bool) (wire.ServerInfo, error) {
	var info wire.ServerInfo
	_, err := c.request(ctx, http.MethodGet, "/server/info", nil, nil, &info)
	if err != nil {
		return wire.ServerInfo{}, err
	}
	web, allowed := accountOrigin(info.WebURL, allowLoopback)
	if !allowed {
		return wire.ServerInfo{}, ErrInternal
	}
	info.WebURL = web
	if !wire.ValidServerID(info.ServerID) || !wire.ValidDeviceName(info.Name) || info.Time <= 0 ||
		info.Policy.IDConnect != nil && !info.Policy.IDConnect.Valid() ||
		info.Policy.PresenceInterval < 1 || info.Policy.PresenceInterval > 24*60*60 ||
		info.Policy.CertTTL < int64((24*time.Hour).Seconds()) || info.Policy.CertTTL > int64((30*24*time.Hour).Seconds()) {
		return wire.ServerInfo{}, ErrInternal
	}
	switch info.Registration {
	case wire.RegistrationClosed, wire.RegistrationInvite, wire.RegistrationOpen:
	default:
		return wire.ServerInfo{}, ErrInternal
	}
	if _, err := signingKeys(info.CertKeys); err != nil {
		return wire.ServerInfo{}, err
	}
	if len(info.TicketKeys) > 0 {
		if _, err := signingKeys(info.TicketKeys); err != nil {
			return wire.ServerInfo{}, err
		}
	}
	c.updateTime(time.Unix(info.Time, 0))
	return info, nil
}

func signingKeys(values []wire.SigningKey) (map[string]ed25519.PublicKey, error) {
	result := make(map[string]ed25519.PublicKey, len(values))
	for _, published := range values {
		key, err := published.PublicKey()
		if err != nil || !wire.ValidKID(published.KID) || result[published.KID] != nil {
			return nil, ErrInternal
		}
		result[published.KID] = key
	}
	if len(result) == 0 {
		return nil, ErrInternal
	}
	return result, nil
}
