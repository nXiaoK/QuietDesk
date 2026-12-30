package kernel

import (
	"bufio"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

func TestAccountOutboundProxy(t *testing.T) {
	target := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		io.WriteString(w, `{"ok":true}`)
	}))
	defer target.Close()
	leaf := sha256.Sum256(target.Certificate().Raw)
	fingerprint := hex.EncodeToString(leaf[:])
	secret := base64.RawURLEncoding.EncodeToString(randomProxyBytes(t))
	authority := make(chan string, 8)
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		authority <- r.Host
		if r.Method != http.MethodConnect || r.Header.Get("Proxy-Authorization") != "Basic "+base64.StdEncoding.EncodeToString([]byte("fixture:"+secret)) {
			w.WriteHeader(http.StatusProxyAuthRequired)
			return
		}
		if r.Host != "[::1]:443" && r.Host != "proxy-dns.invalid:443" {
			w.WriteHeader(http.StatusForbidden)
			return
		}
		upstream, err := net.Dial("tcp", target.Listener.Addr().String())
		if err != nil {
			w.WriteHeader(http.StatusBadGateway)
			return
		}
		defer upstream.Close()
		conn, stream, err := w.(http.Hijacker).Hijack()
		if err != nil {
			return
		}
		defer conn.Close()
		tunnelFixture(conn, stream.Reader, upstream, "HTTP/1.1 200 Connection Established\r\n\r\n")
	}))
	defer proxy.Close()
	proxyAddress := proxy.Listener.Addr().(*net.TCPAddr)
	settings := OutboundProxyConfig{"connect", proxyAddress.IP.String(), uint16(proxyAddress.Port), "fixture", secret}
	request := func(settings OutboundProxyConfig, host, pin string) error {
		t.Helper()
		options := testOptions(t)
		options.OutboundProxy = &settings
		kernel, err := Open(options)
		if err != nil {
			t.Fatal(err)
		}
		defer kernel.Close()
		api := kernel.configuredClient("https://"+host, pin, 0)
		defer api.transport.CloseIdleConnections()
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_, err = api.request(ctx, http.MethodGet, "/test", nil, nil, nil)
		return err
	}
	if err := request(settings, "[::1]", fingerprint); err != nil {
		t.Fatal(err)
	}
	if got := <-authority; got != "[::1]:443" {
		t.Fatalf("IPv6 CONNECT authority = %q", got)
	}
	wrongPin := sha256.Sum256([]byte("other identity"))
	if err := request(settings, "proxy-dns.invalid", hex.EncodeToString(wrongPin[:])); !proxyFailureMessage(err, "服务器证书指纹已改变，请核对服务器配置") {
		t.Fatalf("replacement certificate: %v", err)
	}
	if got := <-authority; got != "proxy-dns.invalid:443" {
		t.Fatalf("remote DNS CONNECT authority = %q", got)
	}
	bad := settings
	bad.Password = "rejected"
	if err := request(bad, "[::1]", fingerprint); !proxyFailureMessage(err, "账号代理要求认证（HTTP 407），请检查代理用户名和密码") {
		t.Fatalf("407: %v", err)
	}
	<-authority
	proxy.Close()
	for range 2 {
		if err := request(settings, target.Listener.Addr().String(), fingerprint); !proxyFailureMessage(err, "无法连接账号代理，请检查代理地址、端口和网络") {
			t.Fatalf("required proxy unavailable: %v", err)
		}
	}
}

func proxyFailureMessage(err error, expected string) bool {
	var failure Error
	return errors.As(err, &failure) && failure.Message == expected
}

func randomProxyBytes(t *testing.T) []byte {
	t.Helper()
	secret := make([]byte, 24)
	if _, err := rand.Read(secret); err != nil {
		t.Fatal(err)
	}
	return secret
}

func tunnelFixture(conn net.Conn, inbound *bufio.Reader, upstream net.Conn, ready string) {
	defer upstream.Close()
	if _, err := io.WriteString(conn, ready); err != nil {
		return
	}
	done := make(chan struct{})
	go func() {
		io.Copy(upstream, inbound)
		upstream.Close()
		close(done)
	}()
	io.Copy(conn, upstream)
	conn.Close()
	<-done
}

func TestAccountSOCKS5ProxyRemoteDNS(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	observed := make(chan string, 1)
	go func() {
		host := ""
		defer func() { observed <- host }()
		conn, err := listener.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		conn.SetDeadline(time.Now().Add(2 * time.Second))
		r := bufio.NewReader(conn)
		greeting := make([]byte, 2)
		if _, err := io.ReadFull(r, greeting); err != nil || greeting[0] != 5 {
			return
		}
		if _, err := io.CopyN(io.Discard, r, int64(greeting[1])); err != nil {
			return
		}
		conn.Write([]byte{5, 0})
		header := make([]byte, 5)
		if _, err := io.ReadFull(r, header); err != nil || header[3] != 3 {
			return
		}
		domain := make([]byte, int(header[4]))
		if _, err := io.ReadFull(r, domain); err != nil {
			return
		}
		host = string(domain)
	}()
	config := OutboundProxyConfig{Protocol: "socks5", Host: "127.0.0.1", Port: uint16(listener.Addr().(*net.TCPAddr).Port)}
	transport, err := config.accountTransport(nil)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	client := &http.Client{Transport: transport}
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, "https://proxy-dns.invalid/", nil)
	if _, err := client.Do(req); err == nil {
		t.Fatal("expected fixture to terminate the tunnel")
	}
	select {
	case host := <-observed:
		if host != "proxy-dns.invalid" {
			t.Fatalf("SOCKS DNS target = %q", host)
		}
	case <-ctx.Done():
		t.Fatal("proxy did not see the target")
	}
}
