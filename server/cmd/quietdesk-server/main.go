package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"quietdesk/account/wire"
	"quietdesk/server/internal/accounts"
	"quietdesk/server/internal/auth"
	"quietdesk/server/internal/clock"
	"quietdesk/server/internal/httpx"
	"quietdesk/server/internal/keys"
	"quietdesk/server/internal/mail"
	"quietdesk/server/internal/oidclogin"
	"quietdesk/server/internal/relay"
	"quietdesk/server/internal/scim"
	"quietdesk/server/internal/secret"
	"quietdesk/server/internal/server"
	"quietdesk/server/internal/store"
	"quietdesk/server/internal/updater"
)

var (
	version  = "0.1.0"
	revision = ""
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, os.Args[1:], os.Stdin, os.Stdout, os.Stderr); err != nil {
		var failure auth.Failure
		if errors.As(err, &failure) {
			fmt.Fprintln(os.Stderr, failure.Response.Error.Message)
		} else {
			fmt.Fprintln(os.Stderr, err)
		}
		os.Exit(1)
	}
}

type options struct {
	dataDir          string
	masterKey        string
	listen           string
	publicURL        string
	tlsCert          string
	tlsKey           string
	proxy            httpx.ProxyPolicy
	kind             string
	username         string
	passwordStdin    bool
	certSHA256       string
	smtpConfig       mail.SMTP
	smtpPasswordFile string
	network          networkOptions
	snapshot         string
	newMasterKey     string
	metricsToken     string
}

const usage = "usage: quietdesk-server serve | updater | init | version | backup | restore | keys list | keys rotate | keys rewrap | admin create | admin reset-password | networks status | networks ensure [options]"

func run(ctx context.Context, args []string, stdin io.Reader, stdout, stderr io.Writer) error {
	if len(args) == 0 {
		return errors.New(usage)
	}
	command := args[0]
	args = args[1:]
	if command == "version" {
		if len(args) != 0 {
			return errors.New(usage)
		}
		_, err := fmt.Fprintln(stdout, version)
		return err
	}
	if command == "updater" {
		return runUpdater(ctx, args, stderr)
	}
	if command == "keys" {
		if len(args) == 0 || (args[0] != "list" && args[0] != "rotate" && args[0] != "rewrap") {
			return errors.New(usage)
		}
		command, args = args[0], args[1:]
	} else if command == "admin" {
		if len(args) == 0 || (args[0] != "create" && args[0] != "reset-password") {
			return errors.New(usage)
		}
		command, args = "admin-"+args[0], args[1:]
	} else if command == "networks" {
		if len(args) == 0 || (args[0] != "status" && args[0] != "ensure") {
			return errors.New(usage)
		}
		command, args = "networks-"+args[0], args[1:]
	} else if command != "serve" && command != "init" && command != "backup" && command != "restore" {
		return errors.New(usage)
	}
	opts, err := parseOptions(command, args, stderr)
	if errors.Is(err, flag.ErrHelp) {
		return nil
	}
	if err != nil {
		return err
	}
	cipher, err := secret.Load(opts.masterKey)
	if err != nil {
		return err
	}
	if command == "init" {
		if err := os.MkdirAll(opts.dataDir, 0700); err != nil {
			return err
		}
	}
	lock, err := store.Lock(opts.dataDir, command == "restore" || command == "rewrap")
	if err != nil {
		return err
	}
	defer lock.Close()
	switch command {
	case "backup":
		return store.Backup(ctx, opts.dataDir, opts.snapshot, snapshotVerifier(cipher))
	case "restore":
		return store.Restore(ctx, opts.dataDir, opts.snapshot, snapshotVerifier(cipher))
	case "serve":
		writer, err := store.LockServer(opts.dataDir)
		if err != nil {
			return err
		}
		defer writer.Close()
	}
	db, err := store.Open(ctx, opts.dataDir, command == "init")
	if err != nil {
		return err
	}
	defer db.Close()
	if command == "rewrap" {
		return rewrap(ctx, db, cipher, opts.newMasterKey)
	}
	ring := keys.Ring{DB: db, Cipher: cipher, Clock: clock.Func(time.Now)}
	if command == "init" {
		id, err := ring.Initialize(ctx)
		if err != nil {
			return err
		}
		_, err = fmt.Fprintln(stdout, id)
		return err
	}
	id, err := ring.ServerID(ctx)
	if err != nil {
		return fmt.Errorf("load server identity: %w", err)
	}
	if err := ring.Ready(ctx); err != nil {
		return fmt.Errorf("load server signing keys: %w", err)
	}
	switch command {
	case "networks-status", "networks-ensure":
		return bootstrapNetwork(ctx, command, opts.network, ring, stdin, stdout)
	case "admin-create", "admin-reset-password":
		return admin(ctx, command, opts, id, ring, stdin, stdout)
	case "list":
		public, err := ring.List(ctx)
		if err != nil {
			return err
		}
		for _, key := range public {
			_, err := fmt.Fprintln(stdout, key.Kind, key.KID, key.Pub)
			if err != nil {
				return err
			}
		}
		return nil
	case "rotate":
		kid, err := ring.Rotate(ctx, keys.Kind(opts.kind))
		if err != nil {
			return err
		}
		_, err = fmt.Fprintln(stdout, kid)
		return err
	default:
		return serve(ctx, opts, id, ring, stderr)
	}
}

func parseOptions(command string, args []string, stderr io.Writer) (options, error) {
	var opts options
	flags := flag.NewFlagSet(command, flag.ContinueOnError)
	flags.SetOutput(stderr)
	flags.StringVar(&opts.dataDir, "data-dir", envOr("QUIETDESK_SERVER_DATA_DIR", "data"), "server data directory")
	flags.StringVar(&opts.masterKey, "master-key-file", os.Getenv("QUIETDESK_SERVER_MASTER_KEY_FILE"), "0600 file with the server encryption key")
	if command == "serve" {
		flags.StringVar(&opts.listen, "listen", envOr("QUIETDESK_SERVER_LISTEN", "127.0.0.1:8443"), "HTTP listen address and port")
		flags.StringVar(&opts.publicURL, "public-url", os.Getenv("QUIETDESK_SERVER_PUBLIC_URL"), "public HTTPS origin")
		flags.StringVar(&opts.tlsCert, "tls-cert", os.Getenv("QUIETDESK_SERVER_TLS_CERT"), "TLS certificate file")
		flags.StringVar(&opts.tlsKey, "tls-key", os.Getenv("QUIETDESK_SERVER_TLS_KEY"), "TLS private key file")
		flags.StringVar(&opts.certSHA256, "public-cert-sha256", os.Getenv("QUIETDESK_SERVER_PUBLIC_CERT_SHA256"), "optional public leaf SHA-256 pin for enrollment links")
		flags.StringVar(&opts.metricsToken, "metrics-token-file", os.Getenv("QUIETDESK_SERVER_METRICS_TOKEN_FILE"), "0600 file with the metrics bearer token")
		flags.StringVar(&opts.smtpConfig.Host, "smtp-host", os.Getenv("QUIETDESK_SERVER_SMTP_HOST"), "SMTP server host")
		flags.IntVar(&opts.smtpConfig.Port, "smtp-port", 0, "SMTP port (default 587, or 465 for implicit TLS)")
		flags.BoolVar(&opts.smtpConfig.ImplicitTLS, "smtp-implicit-tls", false, "establish TLS before SMTP signaling")
		flags.StringVar(&opts.smtpConfig.From, "smtp-from", os.Getenv("QUIETDESK_SERVER_SMTP_FROM"), "SMTP sender address")
		flags.StringVar(&opts.smtpConfig.Username, "smtp-username", os.Getenv("QUIETDESK_SERVER_SMTP_USERNAME"), "SMTP login username")
		flags.StringVar(&opts.smtpPasswordFile, "smtp-password-file", os.Getenv("QUIETDESK_SERVER_SMTP_PASSWORD_FILE"), "0600 SMTP password file")
		flags.BoolVar(&opts.proxy.Enabled, "behind-proxy", false, "accept local HTTP behind an HTTPS reverse proxy")
		flags.Func("trusted-proxy", "trusted non-loopback reverse proxy CIDR (repeatable)", func(value string) error {
			prefix, err := netip.ParsePrefix(value)
			if err != nil || prefix.Bits() == 0 || prefix.Addr().Is4In6() {
				return errors.New("expected a trusted proxy CIDR")
			}
			opts.proxy.Trusted = append(opts.proxy.Trusted, prefix.Masked())
			return nil
		})
	}
	if strings.HasPrefix(command, "admin-") {
		flags.StringVar(&opts.username, "username", "", "admin account username")
		flags.BoolVar(&opts.passwordStdin, "password-stdin", false, "read the password from standard input")
	}
	if strings.HasPrefix(command, "networks-") {
		opts.network.flags(flags, command == "networks-ensure")
	}
	if command == "rotate" {
		flags.StringVar(&opts.kind, "kind", "", "signing key kind: cert or ticket")
	}
	switch command {
	case "backup":
		flags.StringVar(&opts.snapshot, "out", "", "new database snapshot path")
	case "restore":
		flags.StringVar(&opts.snapshot, "in", "", "input database snapshot path")
	case "rewrap":
		flags.StringVar(&opts.newMasterKey, "new-master-key-file", "", "0600 file with the new master key")
	}
	if err := flags.Parse(args); err != nil {
		return options{}, err
	}
	if flags.NArg() != 0 || opts.dataDir == "" || opts.masterKey == "" {
		return options{}, errors.New("--data-dir and --master-key-file must be set")
	}
	if strings.HasPrefix(command, "admin-") && (opts.username == "" || !opts.passwordStdin) {
		return options{}, errors.New("--username and --password-stdin are required")
	}
	switch {
	case command == "backup" && opts.snapshot == "":
		return options{}, errors.New("--out is required")
	case command == "restore" && opts.snapshot == "":
		return options{}, errors.New("--in is required")
	case command == "rewrap" && opts.newMasterKey == "":
		return options{}, errors.New("--new-master-key-file is required")
	}
	if command == "serve" {
		if err := opts.validateNetwork(); err != nil {
			return options{}, err
		}
	}
	return opts, nil
}

func (o *options) validateNetwork() error {
	host, port, err := net.SplitHostPort(o.listen)
	portNumber, numberErr := strconv.ParseUint(port, 10, 16)
	if err != nil || numberErr != nil {
		return errors.New("--listen must contain an address and numeric port")
	}
	if o.proxy.Enabled {
		ip, err := netip.ParseAddr(host)
		if err != nil || (!ip.IsLoopback() && !ip.IsPrivate()) {
			return errors.New("--behind-proxy requires a loopback or private listen address")
		}
		if o.tlsCert != "" || o.tlsKey != "" {
			return errors.New("--behind-proxy requires TLS termination at the reverse proxy")
		}
	} else {
		if o.tlsCert == "" || o.tlsKey == "" {
			return errors.New("--tls-cert and --tls-key are required for direct TLS")
		}
		if len(o.proxy.Trusted) != 0 {
			return errors.New("--trusted-proxy requires --behind-proxy")
		}
	}
	if o.publicURL == "" {
		ip, _ := netip.ParseAddr(host)
		if host == "" || ip.IsUnspecified() || portNumber == 0 {
			return errors.New("--public-url is required for a wildcard host or dynamic port")
		}
		o.publicURL = "https://" + net.JoinHostPort(host, port)
	}
	if !wire.ValidServerURL(o.publicURL, true) {
		return errors.New("--public-url must be an HTTPS origin")
	}
	if o.certSHA256 != "" {
		data, err := hex.DecodeString(o.certSHA256)
		if err != nil || len(data) != 32 {
			return errors.New("--public-cert-sha256 requires a 64-digit SHA-256 fingerprint")
		}
		o.certSHA256 = hex.EncodeToString(data)
	}
	return nil
}

func serve(ctx context.Context, opts options, id string, ring keys.Ring, stderr io.Writer) error {
	var tlsConfig *tls.Config
	if !opts.proxy.Enabled {
		certificate, err := tls.LoadX509KeyPair(opts.tlsCert, opts.tlsKey)
		if err != nil {
			return fmt.Errorf("load TLS certificate and key: %w", err)
		}
		tlsConfig = &tls.Config{Certificates: []tls.Certificate{certificate}, MinVersion: tls.VersionTLS12}
	}
	accessFile, err := os.OpenFile(filepath.Join(opts.dataDir, "server.log"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	defer accessFile.Close()
	logger := slog.New(slog.NewJSONHandler(io.MultiWriter(stderr, accessFile), nil))
	mailer, err := configuredMail(opts)
	if err != nil {
		return err
	}
	token, err := loadMetricsToken(opts.metricsToken)
	if err != nil {
		return err
	}
	updateMgr, err := updater.NewManagerFromEnv(version, revision)
	if err != nil {
		return err
	}
	ctx, stop := context.WithCancel(ctx)
	defer stop()
	providers, err := oidclogin.Load(os.Getenv("QUIETDESK_SERVER_OIDC_CONFIG_FILE"), opts.publicURL)
	if err != nil {
		return err
	}
	provisioning, err := scim.Load(os.Getenv("QUIETDESK_SERVER_SCIM_CONFIG_FILE"), opts.publicURL, providers)
	if err != nil {
		return err
	}
	providers, err = oidclogin.LoadSAML(os.Getenv("QUIETDESK_SERVER_SAML_CONFIG_FILE"), opts.publicURL, providers)
	if err != nil {
		return err
	}
	providers, err = oidclogin.LoadLDAP(os.Getenv("QUIETDESK_SERVER_LDAP_CONFIG_FILE"), opts.publicURL, providers)
	if err != nil {
		return err
	}
	metrics := &httpx.RequestMetrics{}
	app := server.Options{Lifecycle: ctx, ServerID: id, Name: "QuietDesk", Version: version, Revision: revision, PublicURL: opts.publicURL,
		Proxy: opts.proxy, Mail: mailer, CertSHA256: opts.certSHA256, RequestMetrics: metrics, MetricsTokenDigest: token,
		Updater: updateMgr, OIDC: providers, SCIM: provisioning,
		RelayUpdates:     relay.NewUpdateCatalog(filepath.Join(opts.dataDir, "relay-updates")),
		BackupPolicyFile: os.Getenv("QUIETDESK_SERVER_BACKUP_POLICY_FILE"),
		Features:         wire.ServerFeatures{PlatformNetwork: true}}
	handler := httpx.MeasuredHandler(server.Routes(ring.DB, ring, app, logger), opts.proxy, logger, metrics)
	listener, err := net.Listen("tcp", opts.listen)
	if err != nil {
		return err
	}
	defer listener.Close()
	httpServer := &http.Server{
		TLSConfig: tlsConfig,
		Handler:   handler, BaseContext: func(net.Listener) context.Context { return ctx },
		ReadHeaderTimeout: 10 * time.Second, ReadTimeout: 15 * time.Second,
		WriteTimeout: 45 * time.Second, IdleTimeout: 60 * time.Second,
		ErrorLog: slog.NewLogLogger(logger.Handler(), slog.LevelError),
	}
	shutdown := make(chan error, 1)
	go func() {
		<-ctx.Done()
		deadline, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		shutdown <- httpServer.Shutdown(deadline)
	}()
	logger.Info("account server listening", "address", listener.Addr().String(), "version", version)
	if opts.proxy.Enabled {
		err = httpServer.Serve(listener)
	} else {
		err = httpServer.ServeTLS(listener, "", "")
	}
	if errors.Is(err, http.ErrServerClosed) {
		return <-shutdown
	}
	return err
}

func envOr(name, fallback string) string {
	if value := os.Getenv(name); value != "" {
		return value
	}
	return fallback
}

func admin(ctx context.Context, command string, opts options, id string, ring keys.Ring, stdin io.Reader, stdout io.Writer) error {
	data, err := io.ReadAll(io.LimitReader(stdin, 515))
	if err != nil || len(data) == 515 {
		return errors.New("cannot read the password from standard input")
	}
	defer clear(data)
	password := string(bytes.TrimSuffix(bytes.TrimSuffix(data, []byte("\n")), []byte("\r")))
	service := server.NewServices(ring.DB, ring, server.Options{ServerID: id}, nil).Accounts
	if command == "admin-reset-password" {
		if err := service.ResetByAdmin(ctx, opts.username, password); err != nil {
			return err
		}
		_, err := fmt.Fprintln(stdout, "ok")
		return err
	}
	summary, err := service.CreateAdmin(ctx, accounts.NewAccount{Username: opts.username, Password: password})
	if err != nil {
		return err
	}
	_, err = fmt.Fprintln(stdout, summary.ID)
	return err
}

func configuredMail(opts options) (mail.Sender, error) {
	config := opts.smtpConfig
	if config.Host == "" && config.Port == 0 && config.From == "" && config.Username == "" &&
		opts.smtpPasswordFile == "" && !config.ImplicitTLS {
		return nil, nil
	}
	if config.Port == 0 {
		config.Port = 587
		if config.ImplicitTLS {
			config.Port = 465
		}
	}
	if opts.smtpPasswordFile != "" {
		file, err := os.Open(opts.smtpPasswordFile)
		if err != nil {
			return nil, errors.New("cannot open SMTP password file")
		}
		defer file.Close()
		info, err := file.Stat()
		if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0600 {
			return nil, errors.New("SMTP password file must be a regular file with mode 0600")
		}
		data, err := io.ReadAll(io.LimitReader(file, 4097))
		if err != nil || len(data) == 4097 {
			return nil, errors.New("cannot read SMTP password file")
		}
		defer clear(data)
		config.Password = string(bytes.TrimSuffix(bytes.TrimSuffix(data, []byte("\n")), []byte("\r")))
	}
	return mail.NewSMTP(config)
}
