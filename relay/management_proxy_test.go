package relay

import (
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
)

func TestManagementProxyAddresses(t *testing.T) {
	for input, want := range map[string]string{
		"": "", "http://10.0.0.1:3128": "http://10.0.0.1:3128",
		"https://Proxy.Example:8443/": "https://proxy.example:8443",
		"socks5://[2001:db8::1]:1080": "socks5h://[2001:db8::1]:1080",
	} {
		if got, err := NormalizeManagementProxy(input); err != nil || got != want {
			t.Fatalf("proxy normalization failed: %q %v", got, err)
		}
	}
	for _, raw := range []string{"direct", "ftp://x:21", "http://name@x:1", "http://x:1/path", "http://x:1?",
		"proxy:8080", "http://x:0", "http://x:65536", "http://:12", "http://x", "http://x:1#",
		"http://x:12\n", "http://bad_label:3128", "http://x:123?extra=1", "http://a..b:1234"} {
		if _, err := NormalizeManagementProxy(raw); err != ErrManagementProxy {
			t.Errorf("accepted invalid proxy %q", raw)
		}
	}
}

// The test tunnel only forwards CONNECT to the fixture's TLS listener.
func managementTunnel(t *testing.T, addr string) (string, *atomic.Int32) {
	t.Helper()
	var count atomic.Int32
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		if req.Method != http.MethodConnect || req.Host != addr || req.Header.Get("X-QD-Relay-Auth") != "" {
			t.Error("unexpected proxy destination or management credentials outside TLS")
			http.Error(w, "refused", http.StatusForbidden)
			return
		}
		upstream, err := net.Dial("tcp", addr)
		if err != nil {
			t.Error(err)
			return
		}
		defer upstream.Close()
		client, buffer, err := w.(http.Hijacker).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		defer client.Close()
		count.Add(1)
		io.WriteString(client, "HTTP/1.1 200 Connection Established\r\n\r\n")
		go func() {
			io.Copy(upstream, buffer)
			upstream.Close()
		}()
		io.Copy(client, upstream)
	}))
	t.Cleanup(proxy.Close)
	return proxy.URL, &count
}

func TestManagementProxyChangeAndRestart(t *testing.T) {
	cfg, _, _ := testMeterTickets(t, 0, true)
	cfg.UsageKey = randomKey(t)
	image := updateTestELF()
	u, _, artifact := mockRelayRelease(t, "1.2.4", image)
	cfg.Updates = u
	var policy atomic.Pointer[string]
	var reported atomic.Value
	manager := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		body, _ := io.ReadAll(req.Body)
		auth, err := ReadUsageAuth(req.Header)
		if err != nil || auth.Node != cfg.NodeID {
			t.Error("missing node authentication")
		}
		w.Header().Set("Connection", "close")
		switch req.URL.Path {
		case HeartbeatPath:
			beat, err := DecodeHeartbeat(body)
			if err != nil || !auth.VerifyHeartbeat(cfg.UsageKey, body) || strings.Contains(string(body), "://") {
				t.Error("invalid heartbeat or leaked a proxy address")
			}
			reported.Store(beat)
			json.NewEncoder(w).Encode(HeartbeatReply{OK: true, ManagementProxy: policy.Load()})
		case UsagePath:
			if !auth.Verify(cfg.UsageKey, body) {
				t.Error("invalid usage report")
			}
			io.WriteString(w, `{"ok":true}`)
		case UpdateDownloadPath:
			if !auth.VerifyUpdateDownload(cfg.UsageKey, body) {
				t.Error("invalid update request")
			}
			w.Write(image)
		default:
			t.Error("unexpected management route")
		}
	}))
	defer manager.Close()
	cfg.UsageURL, cfg.usageClient = manager.URL+UsagePath, manager.Client()
	first, firstN := managementTunnel(t, manager.Listener.Addr().String())
	second, secondN := managementTunnel(t, manager.Listener.Addr().String())
	cfg.ManagementProxy = first
	newReporter := func() *usageReporter {
		t.Helper()
		r, err := newUsageReporter(cfg)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(r.client.CloseIdleConnections)
		return r
	}
	r := newReporter()
	heartbeat := func() Heartbeat {
		t.Helper()
		if err := r.heartbeat(t.Context(), Snapshot{}, false); err != nil {
			t.Fatal(err)
		}
		return reported.Load().(Heartbeat)
	}
	if heartbeat().ProxyRoute != ProxyRouteID(first) || firstN.Load() != 1 {
		t.Fatal("bootstrap did not use its configured route with a legacy manager")
	}
	policy.Store(&second)
	heartbeat()
	if secondN.Load() != 1 || firstN.Load() != 2 {
		t.Fatal("candidate was not verified through a second tunnel")
	}
	r = newReporter()
	if heartbeat().ProxyRoute != ProxyRouteID(second) {
		t.Fatal("the accepted proxy did not survive a worker restart")
	}
	if err := r.send(t.Context(), UsageReport{}); err != nil {
		t.Fatal(err)
	}
	if err := u.download(t.Context(), r, artifact); err != nil {
		t.Fatal(err)
	}
	if secondN.Load() != 4 || firstN.Load() != 2 {
		t.Fatal("usage or program download bypassed the active proxy")
	}
	// A proxy unable to reach the manager must not cut off future corrections.
	refusing := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusBadGateway)
	}))
	defer refusing.Close()
	policy.Store(&refusing.URL)
	heartbeat()
	if got := heartbeat(); got.ProxyRoute != ProxyRouteID(second) || got.ProxyIssue != "unreachable" {
		t.Fatal("unreachable proxy was accepted or not reported")
	}
	invalid := "http://invalid.example:1234/path"
	policy.Store(&invalid)
	heartbeat()
	if heartbeat().ProxyIssue != "invalid" {
		t.Fatal("invalid remote address was not rejected")
	}
	// An explicit re-bootstrap can recover a stale route on the same image.
	cfg.ProxyEpoch = "next"
	if got := newReporter().proxy.state.Address; got != first {
		t.Fatal("old journal overrode a fresh migration")
	}
	cfg.ProxyEpoch = ""
	direct := ""
	policy.Store(&direct)
	heartbeat()
	r = newReporter()
	n := secondN.Load()
	if got := heartbeat(); got.ProxyRoute != "direct" || got.ProxyIssue != "" || secondN.Load() != n {
		t.Fatal("direct route was not restored")
	}
	if _, err := ReadPrivateFile(filepath.Join(u.dir, proxyStateFile), 4096); err != nil {
		t.Fatal(err)
	}
	// Bootstrap changes must also apply on hosts with no environment proxy.
	cfg.ManagementProxy = ""
	r = newReporter()
	policy.Store(&second)
	heartbeat()
	if newReporter().proxy.state.Address != second {
		t.Fatal("saved proxy missing on a previously direct host")
	}
	cfg.ManagementProxy = "direct"
	if newReporter().proxy.state.Address != "" {
		t.Fatal("explicit direct bootstrap did not override the saved proxy")
	}
	cfg.ManagementProxy, cfg.TicketIssuer = "", strings.Repeat("a", 32)
	if newReporter().proxy.state.Address != "" {
		t.Fatal("saved proxy was reused with a different issuer")
	}
}

func TestManagementProxyPolicyChangedDuringTrial(t *testing.T) {
	cfg, _, _ := testMeterTickets(t, 0, true)
	cfg.UsageKey = randomKey(t)
	cfg.ManagementProxy = "direct"
	var next atomic.Pointer[string]
	manager := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		direct := ""
		reply := HeartbeatReply{OK: true, ManagementProxy: next.Swap(&direct)}
		if *reply.ManagementProxy != "" {
			reply.Update = json.RawMessage(`{"version":"1.2.4"}`)
		}
		json.NewEncoder(w).Encode(reply)
	}))
	defer manager.Close()
	cfg.UsageURL, cfg.usageClient = manager.URL+UsagePath, manager.Client()
	proxy, count := managementTunnel(t, manager.Listener.Addr().String())
	next.Store(&proxy)
	r, err := newUsageReporter(cfg)
	if err != nil {
		t.Fatal(err)
	}
	defer r.client.CloseIdleConnections()
	offer, err := r.sendHeartbeat(t.Context(), Snapshot{}, false)
	if err != nil || count.Load() != 1 || r.proxy.active.Load() != nil || len(offer) != 0 {
		t.Fatalf("a superseded route or update was retained after the trial: %v", err)
	}
}

func TestManagementProxyEnvironment(t *testing.T) {
	// net/http reads the environment once per process.
	if os.Getenv("QD_PROXY_TEST") == "" {
		t.Setenv("QD_PROXY_TEST", "1")
		t.Setenv("HTTPS_PROXY", "http://proxy.example:3128")
		t.Setenv("NO_PROXY", "internal.example")
		cmd := exec.Command(os.Args[0], "-test.run=^TestManagementProxyEnvironment$")
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("%v: %s", err, out)
		}
		return
	}
	cfg, _, _ := testMeterTickets(t, 0, false)
	cfg.UsageKey = randomKey(t)
	for _, tc := range []struct{ host, bootstrap, want string }{
		{"public.example", "", "http://proxy.example:3128"},
		{"internal.example", "", ""},
		{"internal.example", "http://explicit.example:8888", "http://explicit.example:8888"},
		{"public.example", "direct", ""},
	} {
		cfg.UsageURL, cfg.ManagementProxy = "https://"+tc.host+UsagePath, tc.bootstrap
		r, err := newUsageReporter(cfg)
		if err != nil || r.proxy.state.Address != tc.want {
			t.Errorf("unexpected startup route for %s: %v", tc.host, err)
		}
	}
}
