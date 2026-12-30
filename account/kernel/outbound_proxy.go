package kernel

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

// OutboundProxyConfig is supplied through the local bootstrap pipe. It is not persisted by the kernel.
type OutboundProxyConfig struct {
	Protocol string `json:"protocol"`
	Host     string `json:"host"`
	Port     uint16 `json:"port"`
	Username string `json:"username,omitempty"`
	Password string `json:"password,omitempty"`
}

var (
	errProxyEndpoint = errors.New("proxy endpoint unreachable")
	errProxyAuth     = errors.New("proxy authentication rejected")
	errProxyTunnel   = errors.New("proxy tunnel rejected")
)

func (p OutboundProxyConfig) accountTransport(source *http.Transport) (*http.Transport, error) {
	host := p.Host
	if p.Port == 0 || host == "" || len(host) > 253 ||
		(net.ParseIP(host) == nil && strings.ContainsAny(host, ":/@?#[]% \\\r\n\t")) ||
		(p.Username == "") != (p.Password == "") ||
		len(p.Username) > 255 || len(p.Password) > 255 || strings.ContainsAny(p.Username, ":\x00\r\n") {
		return nil, ErrInvalid
	}
	proxy := &url.URL{Host: net.JoinHostPort(host, strconv.Itoa(int(p.Port)))}
	switch p.Protocol {
	case "connect":
		proxy.Scheme = "http"
	case "socks5":
		proxy.Scheme = "socks5h"
	default:
		return nil, ErrInvalid
	}
	if p.Username != "" {
		proxy.User = url.UserPassword(p.Username, p.Password)
	}
	if source == nil {
		source = http.DefaultTransport.(*http.Transport)
	}
	transport := source.Clone()
	transport.Proxy = http.ProxyURL(proxy)
	transport.DialTLS = nil
	transport.DialTLSContext = nil
	dialer := net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second}
	transport.DialContext = func(ctx context.Context, network, address string) (net.Conn, error) {
		conn, err := dialer.DialContext(ctx, network, address)
		if err != nil {
			return nil, errProxyEndpoint
		}
		return conn, nil
	}
	transport.OnProxyConnectResponse = func(_ context.Context, _ *url.URL, _ *http.Request, response *http.Response) error {
		switch response.StatusCode {
		case http.StatusOK:
			return nil
		case http.StatusProxyAuthRequired:
			return errProxyAuth
		default:
			return errProxyTunnel
		}
	}
	return transport, nil
}
