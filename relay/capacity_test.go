//go:build darwin || linux

package relay

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"debug/buildinfo"
	"encoding/binary"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"
)

const (
	capacityCircuits = 50
	capacityDuration = 30 * time.Second
	capacityRecord   = 16 * 1024
	capacityPace     = 64 * time.Millisecond
	capacityIssuer   = "0123456789abcdef0123456789abcdef"
	capacityNode     = "rload"
	capacityKeyID    = "load"
)

type capacityPercentiles struct {
	Samples int     `json:"samples"`
	P50MS   float64 `json:"p50_ms"`
	P95MS   float64 `json:"p95_ms"`
	P99MS   float64 `json:"p99_ms"`
}

func capacityQuantiles(samples []time.Duration) capacityPercentiles {
	slices.Sort(samples)
	if len(samples) == 0 {
		return capacityPercentiles{}
	}
	at := func(percent int) float64 {
		return float64(samples[(len(samples)*percent+99)/100-1]) / float64(time.Millisecond)
	}
	return capacityPercentiles{len(samples), at(50), at(95), at(99)}
}

type capacityDirection struct {
	Name             string              `json:"name"`
	Attempts         int                 `json:"attempts"`
	Errors           int                 `json:"errors"`
	ErrorRate        float64             `json:"error_rate"`
	CircuitsVerified int                 `json:"circuits_verified"`
	PayloadBytes     int64               `json:"payload_bytes"`
	Kbps             float64             `json:"kbps"`
	RecordLatency    capacityPercentiles `json:"record_latency"`
}

type capacityHealth struct {
	Samples     int `json:"samples"`
	PollErrors  int `json:"poll_errors"`
	MinCircuits int `json:"min_active_circuits"`
	MaxCircuits int `json:"max_active_circuits"`
}

type capacityProcess struct {
	WallSeconds float64 `json:"wall_seconds"`
	UserSeconds float64 `json:"user_cpu_seconds"`
	SysSeconds  float64 `json:"system_cpu_seconds"`
	CPUPercent  float64 `json:"average_cpu_percent_of_one_core"`
	PeakRSS     int64   `json:"peak_rss_bytes"`
}

type capacityProfile struct {
	TicketKbps     int64                `json:"ticket_kbps_per_direction"`
	SetupAttempts  int                  `json:"circuit_setup_attempts"`
	SetupErrors    int                  `json:"circuit_setup_errors"`
	SetupErrorRate float64              `json:"circuit_setup_error_rate"`
	SetupLatency   capacityPercentiles  `json:"circuit_setup_latency"`
	Measurement    float64              `json:"measurement_seconds_with_last_record_drain"`
	Health         capacityHealth       `json:"relay_health"`
	Directions     [2]capacityDirection `json:"directions"`
	Process        capacityProcess      `json:"relay_process"`
	Status         string               `json:"status"`
	Issues         []string             `json:"issues,omitempty"`
}

type capacityRelay struct {
	address  string
	health   string
	config   *tls.Config
	signing  ed25519.PrivateKey
	process  *exec.Cmd
	done     <-chan error
	started  time.Time
	stopTime time.Time
}

// TestRelayCircuitCapacity is opt-in because the two profiles each forward for 30 seconds.
func TestRelayCircuitCapacity(t *testing.T) {
	output := os.Getenv("QUIETDESK_RELAY_CAPACITY_OUTPUT")
	if output == "" {
		t.Skip("set QUIETDESK_RELAY_CAPACITY_OUTPUT to a disposable aggregate JSON path")
	}
	started := time.Now()
	binaryPath := filepath.Join(t.TempDir(), "quietdesk-relay")
	build := exec.CommandContext(t.Context(), "go", "build", "-mod=readonly", "-o", binaryPath, "./cmd/quietdesk-relay")
	if data, err := build.CombinedOutput(); err != nil {
		t.Fatalf("build relay CLI: %v\n%s", err, data)
	}
	info, err := buildinfo.ReadFile(binaryPath)
	if err != nil {
		t.Fatal(err)
	}
	var revision string
	for _, setting := range info.Settings {
		if setting.Key == "vcs.revision" {
			revision = setting.Value
		}
	}
	report := struct {
		Schema             int               `json:"schema"`
		RelayRevision      string            `json:"relay_build_git_revision,omitempty"`
		StartedUTC         string            `json:"started_utc"`
		SuiteSeconds       float64           `json:"suite_wall_seconds_including_cli_build"`
		OS                 string            `json:"os"`
		Architecture       string            `json:"architecture"`
		GoVersion          string            `json:"go_version"`
		LogicalCPU         int               `json:"logical_cpus"`
		GOMAXPROCS         int               `json:"gomaxprocs_inherited"`
		Circuits           int               `json:"concurrent_duplex_circuits"`
		DistinctTickets    bool              `json:"distinct_viewer_ticket_per_circuit"`
		Transport          string            `json:"transport"`
		UsageReporting     bool              `json:"usage_reporting"`
		RecordBytes        int               `json:"record_payload_bytes"`
		OfferedKbps        int               `json:"maximum_offered_kbps_per_circuit_direction"`
		MinimumRecordGapMS float64           `json:"minimum_record_start_gap_ms"`
		SampleSeconds      float64           `json:"target_measurement_seconds_per_profile"`
		Profiles           []capacityProfile `json:"profiles"`
	}{
		Schema: 1, RelayRevision: revision, StartedUTC: started.UTC().Format(time.RFC3339), OS: runtime.GOOS, Architecture: runtime.GOARCH,
		GoVersion: runtime.Version(), LogicalCPU: runtime.NumCPU(), GOMAXPROCS: runtime.GOMAXPROCS(0),
		Circuits: capacityCircuits, DistinctTickets: true, Transport: "loopback_tls_tcp",
		UsageReporting: false, RecordBytes: capacityRecord,
		OfferedKbps: capacityRecord * 8 / int(capacityPace.Milliseconds()), MinimumRecordGapMS: float64(capacityPace.Milliseconds()),
		SampleSeconds: capacityDuration.Seconds(),
	}
	for _, rate := range []int64{0, 1000} {
		p := runCapacityProfile(t, binaryPath, rate)
		report.Profiles = append(report.Profiles, p)
		t.Logf("rate=%d kbps/circuit/direction, status=%s, setup errors=%d, active=%d..%d, verified throughput=%.1f/%.1f kbps",
			rate, p.Status, p.SetupErrors, p.Health.MinCircuits, p.Health.MaxCircuits, p.Directions[0].Kbps, p.Directions[1].Kbps)
		if p.Status != "ok" {
			t.Errorf("relay capacity profile %d: %s", rate, p.Status)
		}
	}
	report.SuiteSeconds = time.Since(started).Seconds()
	data, err := json.MarshalIndent(report, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(output, append(data, '\n'), 0600); err != nil {
		t.Fatal(err)
	}
}

func startCapacityRelay(t *testing.T, binaryPath string) *capacityRelay {
	t.Helper()
	dir := t.TempDir()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	localIP := net.IPv4(127, 0, 0, 1)
	template := &x509.Certificate{SerialNumber: big.NewInt(1), NotBefore: now.Add(-time.Minute), NotAfter: now.Add(5 * time.Minute),
		IPAddresses: []net.IP{localIP}, BasicConstraintsValid: true, IsCA: true,
		KeyUsage: x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	keyDER, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	cert := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	root := x509.NewCertPool()
	if !root.AppendCertsFromPEM(cert) {
		t.Fatal("invalid synthetic TLS certificate")
	}
	pub, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	for name, content := range map[string][]byte{
		"cert.pem": cert, "key.pem": pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER}),
		"public": []byte(capacityKeyID + " " + ticketB64.EncodeToString(pub) + "\n"),
	} {
		if err := os.WriteFile(filepath.Join(dir, name), content, 0600); err != nil {
			t.Fatal(err)
		}
	}
	healthSocket, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	health := healthSocket.Addr().String()
	if err := healthSocket.Close(); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(binaryPath, "--listen", "127.0.0.1:0", "--health", health, "--cert", "cert.pem", "--key", "key.pem",
		"--ticket-key-file", "public", "--ticket-issuer", capacityIssuer, "--node-id", capacityNode)
	cmd.Dir = dir
	stderr := new(bytes.Buffer)
	cmd.Stderr = stderr
	pipe, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	started := time.Now()
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	done, ready := make(chan error, 1), make(chan string, 1)
	node := &capacityRelay{health: "http://" + health + "/healthz", config: &tls.Config{RootCAs: root, MinVersion: tls.VersionTLS12},
		signing: private, process: cmd, done: done, started: started}
	t.Cleanup(func() { _, _ = node.stop(); clear(private) })
	go func() {
		scanner := bufio.NewScanner(pipe)
		if scanner.Scan() {
			ready <- scanner.Text()
		}
		close(ready)
		_, _ = io.Copy(io.Discard, pipe)
		done <- cmd.Wait()
	}()
	select {
	case line := <-ready:
		addr, ok := strings.CutPrefix(line, "QuietDesk relay listening on ")
		if !ok || !strings.HasPrefix(addr, "127.0.0.1:") {
			_, err := node.stop()
			t.Fatalf("relay CLI did not publish a loopback listener: %v\n%s", err, stderr.String())
		}
		node.address = addr
	case <-time.After(5 * time.Second):
		_, _ = node.stop()
		t.Fatal("relay CLI did not become ready")
	}
	return node
}

func (r *capacityRelay) stop() (capacityProcess, error) {
	var err error
	if r.stopTime.IsZero() {
		_ = r.process.Process.Signal(syscall.SIGTERM)
		select {
		case err = <-r.done:
		case <-time.After(3 * time.Second):
			_ = r.process.Process.Kill()
			err = <-r.done
		}
		r.stopTime = time.Now()
	}
	state := r.process.ProcessState
	wall := r.stopTime.Sub(r.started).Seconds()
	user, system := state.UserTime().Seconds(), state.SystemTime().Seconds()
	usage := state.SysUsage().(*syscall.Rusage)
	rss := int64(usage.Maxrss)
	if runtime.GOOS == "linux" {
		rss *= 1024
	}
	return capacityProcess{wall, user, system, (user + system) * 100 / wall, rss}, err
}

func capacityTicket(key ed25519.PrivateKey, kind, device, target string, rate int64, expires int64) (string, error) {
	claims := struct {
		relayTicket
		Target string `json:"tgt,omitempty"`
	}{relayTicket{Version: 1, KID: capacityKeyID, Issuer: capacityIssuer, Kind: kind, Node: capacityNode,
		Device: device, Expires: expires, Kbps: &rate}, target}
	payload, err := json.Marshal(claims)
	if err != nil {
		return "", err
	}
	signature := ed25519.Sign(key, append([]byte(ticketLabel), payload...))
	return "QDT1." + ticketB64.EncodeToString(payload) + "." + ticketB64.EncodeToString(signature), nil
}

type capacityCircuit struct {
	host, viewer, peer net.Conn
	setup              time.Duration
}

func (c capacityCircuit) close() {
	for _, conn := range []net.Conn{c.viewer, c.peer, c.host} {
		if conn != nil {
			_ = conn.Close()
		}
	}
}

func (r *capacityRelay) openCircuit(index int, rate int64) (_ capacityCircuit, err error) {
	var c capacityCircuit
	defer func() {
		if err != nil {
			c.close()
		}
	}()
	host := fmt.Sprintf("00000000-0000-4000-8000-%012x", 2*index+1)
	viewer := fmt.Sprintf("00000000-0000-4000-8000-%012x", 2*index+2)
	expiry := time.Now().Add(time.Minute).Unix()
	hostTicket, err := capacityTicket(r.signing, "host", host, "", 0, expiry)
	if err != nil {
		return c, err
	}
	viewerTicket, err := capacityTicket(r.signing, "viewer", viewer, host, rate, expiry)
	if err != nil {
		return c, err
	}
	var owner [32]byte
	if _, err := rand.Read(owner[:]); err != nil {
		return c, err
	}
	start := time.Now()
	deadline := start.Add(8 * time.Second)
	dial := func() (net.Conn, error) {
		conn, err := tls.DialWithDialer(&net.Dialer{Deadline: deadline}, "tcp", r.address, r.config)
		if err == nil {
			err = conn.SetDeadline(deadline)
		}
		return conn, err
	}
	if c.host, err = dial(); err != nil {
		return c, err
	}
	if err := WriteMessage(c.host, Message{Op: "register", DeviceID: host, Ticket: &hostTicket, OwnerKey: owner[:]}); err != nil {
		return c, err
	}
	registration, err := capacityReply(c.host, "registered")
	if err != nil {
		return c, err
	}
	if c.viewer, err = dial(); err != nil {
		return c, err
	}
	if err := WriteMessage(c.viewer, Message{Op: "connect", DeviceID: host, Ticket: &viewerTicket}); err != nil {
		return c, err
	}
	circuit, err := capacityReply(c.host, "incoming")
	if err != nil {
		return c, err
	}
	if c.peer, err = dial(); err != nil {
		return c, err
	}
	if err := WriteMessage(c.peer, Message{Op: "accept", DeviceID: host, Ticket: &hostTicket,
		Registration: registration.Registration, CircuitID: circuit.CircuitID}); err != nil {
		return c, err
	}
	for _, conn := range []net.Conn{c.viewer, c.peer} {
		if _, err := capacityReply(conn, "ready"); err != nil {
			return c, err
		}
	}
	c.setup = time.Since(start)
	return c, nil
}

func capacityReply(conn net.Conn, op string) (Message, error) {
	message, err := ReadMessage(conn)
	if err == nil && message.Op != op {
		return Message{}, fmt.Errorf("relay did not return %s", op)
	}
	return message, err
}

type capacityFlow struct {
	direction int
	attempts  int
	errors    int
	latencies []time.Duration
	ended     time.Time
}

func relayCapacityFlow(src, dst net.Conn, stream int, direction int, start, until time.Time) capacityFlow {
	stats := capacityFlow{direction: direction}
	send, receive := make([]byte, capacityRecord), make([]byte, capacityRecord)
	for i := range send {
		send[i] = byte(i)
	}
	binary.BigEndian.PutUint16(send[8:10], uint16(stream))
	send[10] = byte(direction)
	for next := start; next.Before(until); {
		time.Sleep(time.Until(next))
		started := time.Now()
		if !started.Before(until) {
			break
		}
		next = started.Add(capacityPace)
		stats.attempts++
		binary.BigEndian.PutUint64(send, uint64(stats.attempts))
		if n, err := src.Write(send); err != nil || n != len(send) {
			stats.errors++
			break
		}
		if _, err := io.ReadFull(dst, receive); err != nil || !bytes.Equal(send, receive) {
			stats.errors++
			break
		}
		stats.ended = time.Now()
		stats.latencies = append(stats.latencies, stats.ended.Sub(started))
	}
	return stats
}

func sampleCapacityHealth(ctx context.Context, endpoint string, initial Snapshot) capacityHealth {
	client := &http.Client{Transport: &http.Transport{}, Timeout: time.Second,
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error { return http.ErrUseLastResponse }}
	defer client.CloseIdleConnections()
	health := capacityHealth{Samples: 1, MinCircuits: initial.ActiveTunnels, MaxCircuits: initial.ActiveTunnels}
	ticks := time.NewTicker(time.Second)
	defer ticks.Stop()
	for {
		select {
		case <-ctx.Done():
			return health
		case <-ticks.C:
			sample, err := queryCapacityHealth(ctx, client, endpoint)
			if err != nil {
				if ctx.Err() == nil {
					health.PollErrors++
				}
				continue
			}
			health.Samples++
			health.MinCircuits = min(health.MinCircuits, sample.ActiveTunnels)
			health.MaxCircuits = max(health.MaxCircuits, sample.ActiveTunnels)
		}
	}
}

func queryCapacityHealth(ctx context.Context, client *http.Client, endpoint string) (Snapshot, error) {
	var sample Snapshot
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return sample, err
	}
	response, err := client.Do(req)
	if err != nil {
		return sample, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return sample, fmt.Errorf("health endpoint status %d", response.StatusCode)
	}
	err = json.NewDecoder(io.LimitReader(response.Body, 8192)).Decode(&sample)
	return sample, err
}

func runCapacityProfile(t *testing.T, binaryPath string, rate int64) (result capacityProfile) {
	t.Helper()
	result.TicketKbps, result.SetupAttempts = rate, capacityCircuits
	result.Directions[0].Name, result.Directions[1].Name = "viewer_to_host", "host_to_viewer"
	node := startCapacityRelay(t, binaryPath)
	defer func() {
		var err error
		result.Process, err = node.stop()
		if err != nil {
			t.Errorf("relay CLI did not exit normally: %v", err)
			result.Status = "relay_exit_error"
			result.Issues = append(result.Issues, result.Status)
		}
	}()
	type setup struct {
		circuit capacityCircuit
		err     error
	}
	setups := make(chan setup, capacityCircuits)
	for i := range capacityCircuits {
		go func() {
			circuit, err := node.openCircuit(i, rate)
			setups <- setup{circuit, err}
		}()
	}
	ready := make([]capacityCircuit, 0, capacityCircuits)
	var setupTimes []time.Duration
	for range capacityCircuits {
		outcome := <-setups
		if outcome.err != nil {
			result.SetupErrors++
			continue
		}
		defer outcome.circuit.close()
		ready = append(ready, outcome.circuit)
		setupTimes = append(setupTimes, outcome.circuit.setup)
	}
	result.SetupErrorRate = float64(result.SetupErrors) / capacityCircuits
	result.SetupLatency = capacityQuantiles(setupTimes)
	if len(ready) == 0 {
		result.Status = "no_established_circuits"
		return result
	}
	client := &http.Client{Transport: &http.Transport{}, Timeout: time.Second,
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error { return http.ErrUseLastResponse }}
	defer client.CloseIdleConnections()
	var initial Snapshot
	checkUntil := time.Now().Add(2 * time.Second)
	for {
		sample, err := queryCapacityHealth(t.Context(), client, node.health)
		if err == nil && sample.ActiveTunnels == len(ready) {
			initial = sample
			break
		}
		if time.Now().After(checkUntil) {
			result.Status = "missing_initial_concurrency"
			return result
		}
		time.Sleep(10 * time.Millisecond)
	}

	start := time.Now().Add(100 * time.Millisecond)
	until := start.Add(capacityDuration)
	for _, circuit := range ready {
		for _, conn := range []net.Conn{circuit.viewer, circuit.peer} {
			if err := conn.SetDeadline(until.Add(2 * time.Second)); err != nil {
				result.Status = "cannot_set_transfer_deadlines"
				return result
			}
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	monitor := make(chan capacityHealth, 1)
	go func() { monitor <- sampleCapacityHealth(ctx, node.health, initial) }()
	flows := make(chan capacityFlow, 2*len(ready))
	for index, circuit := range ready {
		go func() { flows <- relayCapacityFlow(circuit.viewer, circuit.peer, index, 0, start, until) }()
		go func() { flows <- relayCapacityFlow(circuit.peer, circuit.viewer, index, 1, start, until) }()
	}
	var samples [2][]time.Duration
	ended := until
	for range 2 * len(ready) {
		flow := <-flows
		d := &result.Directions[flow.direction]
		d.Attempts += flow.attempts
		d.Errors += flow.errors
		if len(flow.latencies) > 0 {
			d.CircuitsVerified++
		}
		samples[flow.direction] = append(samples[flow.direction], flow.latencies...)
		if flow.ended.After(ended) {
			ended = flow.ended
		}
	}
	cancel()
	result.Health = <-monitor
	result.Measurement = ended.Sub(start).Seconds()
	result.Status = "ok"
	if result.SetupErrors != 0 || result.Health.PollErrors != 0 || result.Health.MinCircuits != capacityCircuits ||
		result.Health.MaxCircuits != capacityCircuits || result.Health.Samples < 20 {
		result.Status = "concurrency_not_sustained"
		result.Issues = append(result.Issues, result.Status)
	}
	expected := 0.0
	if rate != 0 {
		expected = float64(rate * capacityCircuits)
	} else {
		expected = float64(capacityCircuits * capacityRecord * 8 / int(capacityPace.Milliseconds()))
	}
	for index := range result.Directions {
		d := &result.Directions[index]
		if d.Attempts > 0 {
			d.ErrorRate = float64(d.Errors) / float64(d.Attempts)
		}
		d.PayloadBytes = int64(len(samples[index]) * capacityRecord)
		d.Kbps = float64(d.PayloadBytes) * 8 / (1000 * result.Measurement)
		d.RecordLatency = capacityQuantiles(samples[index])
		if d.Errors != 0 || d.CircuitsVerified != capacityCircuits || d.Kbps < expected*0.85 || d.Kbps > expected*1.15 {
			result.Status = "forwarding_profile_not_met"
			result.Issues = append(result.Issues, d.Name+": "+result.Status)
		}
	}
	return result
}
