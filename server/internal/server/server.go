package server

import (
	"context"
	"database/sql"
	"log/slog"
	"net/http"
	"time"

	"quietdesk/account/wire"
	"quietdesk/server/internal/config"
	"quietdesk/server/internal/events"
	"quietdesk/server/internal/httpx"
	"quietdesk/server/internal/keys"
	"quietdesk/server/internal/mail"
	"quietdesk/server/internal/oidclogin"
	"quietdesk/server/internal/relay"
	"quietdesk/server/internal/scim"
	"quietdesk/server/internal/updater"
)

type Options struct {
	BackupPolicyFile   string
	OIDC               *oidclogin.Registry
	SCIM               *scim.Config
	ServerID           string
	Name               string
	Version            string
	Revision           string
	PublicURL          string
	Features           wire.ServerFeatures
	Proxy              httpx.ProxyPolicy
	Mail               mail.Sender
	Events             events.Publisher
	CertSHA256         string
	Mount              func(*http.ServeMux, *Services)
	Lifecycle          context.Context
	RequestMetrics     *httpx.RequestMetrics
	MetricsTokenDigest []byte
	Updater            *updater.Manager
	RelayUpdates       *relay.UpdateCatalog
}

func Routes(db *sql.DB, ring keys.Ring, options Options, logger *slog.Logger) *http.ServeMux {
	mux := http.NewServeMux()
	services := NewServices(db, ring, options, logger)
	services.mountAuth(mux)
	services.mountDirectory(mux)
	services.mountManagedMachines(mux)
	services.mountWake(mux)
	services.mountAddressBook(mux)
	services.mountOrganizations(mux)
	scim.Mount(mux, options.SCIM, db, services.Organizations.Audit, options.Proxy)
	services.mountReports(mux)
	mux.Handle("POST "+wire.APIPrefix+wire.ClientIncidentPath, services.Guard.Device(http.HandlerFunc(services.clientIncident)))
	mux.Handle("POST "+wire.APIPrefix+wire.ConnectionReportPath, services.Guard.Device(http.HandlerFunc(services.connectionReport)))
	services.mountLines(mux)
	services.mountSessions(mux)
	services.mountAssist(mux)
	services.mountBrowserHost(mux)
	services.mountWeb(mux)
	services.mountMetrics(mux)
	services.startDirectory(options.Lifecycle)
	services.startOrganizationNotices(options.Lifecycle)
	services.startOrganizationWebhooks(options.Lifecycle)
	services.startAbuse(options.Lifecycle)
	services.startRetention(options.Lifecycle)
	if options.Mount != nil {
		options.Mount(mux, services)
	}
	mux.Handle("GET "+wire.APIPrefix+"/server/info", services.publicIngress(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ctx := r.Context()
		settings, err := config.Read(ctx, db)
		if err != nil {
			logger.Error("cannot load service settings")
			httpx.Error(w, wire.CodeUnavailable, "服务暂不可用")
			return
		}
		certs, tickets, err := ring.PublicKeys(ctx)
		if err != nil || len(certs) == 0 || len(tickets) == 0 {
			logger.Error("cannot load service public keys")
			httpx.Error(w, wire.CodeUnavailable, "服务暂不可用")
			return
		}
		features := options.Features
		features.PublicNodeSelection = true
		features.PublicDERPUsage = true
		features.DeviceRecordID = true
		features.PublicDirect = true
		features.ManagedMachines = true
		features.WindowsBootCheck = true
		features.WakeRelay = true
		features.AddressBook = true
		features.SessionNotes = true
		features.Organizations = true
		features.BrowserHost = true
		features.RelayConfigs = true
		features.Reports = true
		features.ClientIncidents = true
		features.ConnectionReports = true
		features.PersonalLines = settings.PersonalLines
		features.PlatformRelayList = settings.PlatformRelayList && settings.PlatformRelay
		features.ClientRouteSwitch = settings.ClientRouteSwitch
		features.PlatformRelay, features.IDConnect = false, false
		if settings.PlatformRelay {
			features.PlatformRelay, err = services.Relay.Available(ctx)
			features.RelayReselect = features.PlatformRelay
		}
		if err == nil && settings.IDConnect {
			features.IDConnect = features.PlatformRelay
			if !features.IDConnect {
				features.IDConnect, err = services.Lines.CanGrant(ctx)
			}
		}
		if err != nil {
			logger.Error("cannot load route availability")
			httpx.Error(w, wire.CodeUnavailable, "服务暂不可用")
			return
		}
		features.ScopedAssist = true
		features.OrganizationIdleLock = features.Organizations
		features.TemporaryAssist = settings.TemporaryAssist && settings.IDConnect && features.PlatformRelay
		features.MailConfigured = nil
		if configured, mailErr := services.Mail.AvailableIn(ctx, db); mailErr == nil {
			features.MailConfigured = &configured
		}
		httpx.JSON(w, http.StatusOK, wire.ServerInfo{
			ServerID: options.ServerID, Name: options.Name, Version: options.Version,
			Time: ring.Clock.Now().Unix(), Registration: settings.Registration, WebURL: settings.Origin(options.PublicURL),
			Features: features, CertKeys: certs, TicketKeys: tickets,
			Policy: settings.Policy,
		})
	})))
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) {
		ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
		defer cancel()
		databaseReady := db.PingContext(ctx) == nil
		keysReady := databaseReady && ring.Ready(ctx) == nil
		ready := databaseReady && keysReady
		status := http.StatusOK
		if !ready {
			status = http.StatusServiceUnavailable
		}
		httpx.JSON(w, status, struct {
			OK       bool `json:"ok"`
			Database bool `json:"database"`
			Keys     bool `json:"keys"`
		}{ready, databaseReady, keysReady})
	})
	return mux
}
