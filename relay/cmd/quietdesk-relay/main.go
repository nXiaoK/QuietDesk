package main

import (
	"context"
	"crypto/ed25519"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/signal"
	relay "quietdesk/relay"
	"runtime"
	"strings"
	"syscall"
	"time"
)

var errUpdateRestart = errors.New("relay update ready")

func main() {
	listen := flag.String("listen", ":443", "service TCP and UDP address")
	certificate := flag.String("cert", "", "server certificate chain PEM path")
	privateKey := flag.String("key", "", "server private key PEM path")
	accessFile := flag.String("access-key-file", "", "private file containing a 256-bit hexadecimal service access key")
	ticketFile := flag.String("ticket-key-file", "", "file containing ticket key IDs and base64url Ed25519 public keys")
	ticketIssuer := flag.String("ticket-issuer", "", "32-character account service server ID")
	nodeID := flag.String("node-id", "", "relay node ID used by the account service")
	usageURL := flag.String("usage-url", "", "HTTPS account service relay usage endpoint")
	usageKeyFile := flag.String("usage-key-file", "", "private file containing the 256-bit hexadecimal usage key")
	state := flag.String("state", "relay-state/state.json", "private durable device ownership state")
	health := flag.String("health", "127.0.0.1:9091", "loopback HTTP health address; empty disables")
	maxConnections := flag.Int("max-connections", 1024, "technical socket resource bound")
	maxDevices := flag.Int("max-devices", 4096, "technical durable owner and live ticket registration bounds")
	check := flag.Bool("check-config", false, "validate certificates and authorization configuration without listening")
	updateDir := flag.String("update-dir", os.Getenv("QUIETDESK_RELAY_UPDATE_DIR"), "private directory for management-delivered signed Linux updates")
	version := flag.Bool("version", false, "print the relay release version and exit")
	flag.Parse()
	if *version {
		fmt.Println(relay.NormalizedServerVersion())
		return
	}
	var updates *relay.NodeUpdates
	var err error
	if !*check && *updateDir != "" && *usageURL != "" {
		updates, err = relay.OpenNodeUpdates(*updateDir)
		if err == nil && os.Getenv(relay.UpdateWorkerEnv) != "1" {
			var executable string
			executable, err = os.Executable()
			if err == nil {
				ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
				err = updates.Supervise(ctx, executable, os.Args[1:])
				stop()
			}
			if err == nil {
				return
			}
		}
	}
	if err == nil {
		err = run(*listen, *certificate, *privateKey, *accessFile, *ticketFile, *ticketIssuer, *nodeID, *usageURL, *usageKeyFile,
			*state, *health, *maxConnections, *maxDevices, *check, updates)
	}
	if errors.Is(err, errUpdateRestart) {
		os.Exit(relay.UpdateRestartExit)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "Relay stopped:", err)
		os.Exit(1)
	}

}

func run(address, certificate, privateKey, accessFile, ticketFile, ticketIssuer, nodeID, usageURL, usageKeyFile, state, health string, maxConnections, maxDevices int, check bool, updates *relay.NodeUpdates) error {
	if certificate == "" || privateKey == "" {
		return fmt.Errorf("cert and key are required")
	}
	if accessFile == "" && ticketFile == "" {
		return fmt.Errorf("access-key-file or ticket-key-file is required")
	}
	var access []byte
	if accessFile != "" {
		if state == "" {
			return fmt.Errorf("state is required with access-key-file")
		}
		data, err := relay.ReadPrivateFile(accessFile, 128)
		if err != nil {
			return fmt.Errorf("cannot read access key file")
		}
		access, err = hex.DecodeString(strings.TrimSpace(string(data)))
		if err != nil || len(access) != 32 {
			return fmt.Errorf("access key file must contain 64 hexadecimal characters")
		}
	}
	var keys map[string]ed25519.PublicKey
	if ticketFile != "" {
		var err error
		keys, err = relay.ReadTicketKeys(ticketFile)
		if err != nil {
			return fmt.Errorf("cannot load ticket public keys: %w", err)
		}
	}
	identity, err := tls.LoadX509KeyPair(certificate, privateKey)
	if err != nil {
		return fmt.Errorf("cannot load server certificate/key: %w", err)
	}
	var usageKey []byte
	if usageKeyFile != "" {
		data, err := relay.ReadPrivateFile(usageKeyFile, 128)
		if err != nil {
			return fmt.Errorf("cannot read private usage key file")
		}
		usageKey, err = hex.DecodeString(strings.TrimSpace(string(data)))
		clear(data)
		defer clear(usageKey)
		if err != nil || len(usageKey) != 32 {
			return fmt.Errorf("usage key file must contain 64 hexadecimal characters")
		}
	}
	server, err := relay.NewServer(relay.Config{
		AccessKey: access, TicketKeys: keys, TicketIssuer: ticketIssuer, NodeID: nodeID,
		StatePath: state, MaxConnections: maxConnections, MaxDevices: maxDevices,
		UsageURL: usageURL, UsageKey: usageKey, Updates: updates,
	})
	if err != nil {
		return err
	}
	defer server.Close()
	if check {
		return nil
	}
	listener, err := tls.Listen("tcp", address, &tls.Config{Certificates: []tls.Certificate{identity}, MinVersion: tls.VersionTLS12})
	if err != nil {
		return err
	}
	defer listener.Close()
	// Only Linux spreads the flows of a shared port across its sockets.
	shards := 1
	if runtime.GOOS == "linux" {
		shards = min(runtime.NumCPU(), 8)
	}
	sockets, err := relay.ListenDatagrams(listener.Addr().String(), shards)
	if err != nil {
		return err
	}
	for _, socket := range sockets {
		defer socket.Close()
		if udpConn, ok := socket.(*net.UDPConn); ok {
			_ = udpConn.SetReadBuffer(4 << 20)
			_ = udpConn.SetWriteBuffer(4 << 20)
		}
	}
	var probeUDP net.PacketConn
	if udpConn, ok := sockets[0].(*net.UDPConn); ok {
		probeAddress := *udpConn.LocalAddr().(*net.UDPAddr)
		if probeAddress.Port < 65535 {
			probeAddress.Port++
			if conn, err := net.ListenUDP("udp", &probeAddress); err == nil {
				probeUDP = conn
				defer probeUDP.Close()
			}
		}
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	var healthServer *http.Server
	if health != "" {
		host, _, err := net.SplitHostPort(health)
		if err != nil || net.ParseIP(host) == nil || !net.ParseIP(host).IsLoopback() {
			return fmt.Errorf("health endpoint must bind a loopback IP")
		}
		mux := http.NewServeMux()
		mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			json.NewEncoder(w).Encode(server.Snapshot())
		})
		healthServer = &http.Server{Addr: health, Handler: mux, ReadHeaderTimeout: 5 * time.Second}
		healthListener, err := net.Listen("tcp", health)
		if err != nil {
			return fmt.Errorf("cannot bind health endpoint: %w", err)
		}
		go func() {
			if err := healthServer.Serve(healthListener); err != nil && err != http.ErrServerClosed {
				server.Close()
			}
		}()
		defer healthServer.Close()
	}
	go func() { <-ctx.Done(); server.Close() }()
	fmt.Fprintln(os.Stdout, "QuietDesk relay listening on", listener.Addr())
	if updates != nil {
		if err := relay.ReportUpdateWorkerReady(); err != nil {
			return err
		}
	}
	err = server.ServeDatagrams(listener, sockets, probeUDP)
	if err == nil && server.RestartForUpdate() {
		return errUpdateRestart
	}
	return err
}
