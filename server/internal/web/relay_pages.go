package web

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"quietdesk/account/wire"
	protocol "quietdesk/relay"
	"quietdesk/server/internal/audit"
	"quietdesk/server/internal/config"
	"quietdesk/server/internal/relay"
)

type relayRow struct {
	relay.Node
	State, Command         string
	CheckCurrentKey        bool
	BeatFresh              bool
	Usage                  relay.DailyUsage
	Version, VersionSource string
	VersionAt              int64
	NewerVersion           string
}

type relayPage struct {
	Rows                []relayRow
	Form                relay.Node
	Super, Editing      bool
	KeyFile, CurrentKey string
	UsageKey, UsageNode string
	Catalog             *relay.UpdateCatalogStatus
}

func (w *Web) relayRows(ctx context.Context, currentKey string) ([]relayRow, error) {
	nodes, err := w.Relay.List(ctx)
	if err != nil {
		return nil, err
	}
	now := w.Clock.Now()
	settings, err := config.Read(ctx, w.DB)
	if err != nil {
		return nil, err
	}
	origin := settings.Origin(w.PublicURL)
	rows := make([]relayRow, 0, len(nodes))
	for _, node := range nodes {
		endpoint, _ := url.Parse(node.Address)
		usage, err := w.Relay.NodeUsage(ctx, node.ID, protocol.UsageDay(now))
		if err != nil {
			return nil, err
		}
		command := fmt.Sprintf("quietdesk-relay --listen :%s --cert /path/relay.crt --key /path/relay.key --ticket-key-file /path/ticket-keys.txt --ticket-issuer %s --node-id %s",
			endpoint.Port(), w.Relay.ServerID, node.ID)
		if node.UsageConfigured && strings.HasPrefix(origin, "https://") {
			urlArgument := "'" + strings.ReplaceAll(origin+protocol.UsagePath, "'", "'\\''") + "'"
			command += " --usage-url " + urlArgument + " --usage-key-file /path/usage-key.txt"
		}
		row := relayRow{Node: node, State: node.State(now), BeatFresh: node.Beat.Fresh(now), CheckCurrentKey: node.Enabled && currentKey != "" && node.Health.SignerKID != currentKey,
			Command: command, Usage: usage, Version: node.Health.Version, VersionSource: "TLS 探测", VersionAt: node.Health.CheckedAt}
		if node.Beat.RelayVersion != "" && (row.Version == "" || node.Beat.At >= row.VersionAt) {
			row.Version, row.VersionSource, row.VersionAt = node.Beat.RelayVersion, "节点心跳", node.Beat.At
		}
		rows = append(rows, row)
	}
	return rows, nil
}

func (w *Web) relays(response http.ResponseWriter, request *http.Request, session *Session) {
	ctx := request.Context()
	page := Page{Title: "平台中继", View: "relays", Session: session}
	data := relayPage{Super: session.Account.Role == "superadmin", Form: relay.Node{Enabled: true}}
	if request.Method == http.MethodPost {
		id, action := collected(request, "id"), request.PostForm.Get("action")
		ctx = audit.WithOperator(ctx, session.Account.ID, w.ClientIP(request))
		if action != "refresh-release" && !wire.ValidRelayNodeID(id) {
			w.fail(response, request, session, badInput("请输入有效的中继节点标识"))
			return
		}
		var err error
		shouldCheck := false
		switch action {
		case "refresh-release":
			if w.Relay.Updates == nil {
				page.Problem = "管理端尚未配置中继程序更新源。"
			} else {
				w.Relay.Updates.RequestRefresh()
				page.Message = "已请求管理端检查发行版本并同步程序。"
				err = w.record(ctx, w.DB, session, request, "relay.update.check", "")
			}
		case "enable-auto-update", "disable-auto-update":
			enable := action == "enable-auto-update"
			err = w.Relay.SetAutoUpdate(ctx, id, enable)
			if enable {
				page.Message = "已开启该节点的自动下发。支持托管更新的节点会在心跳时检查可用版本。"
			} else {
				page.Message = "已暂停向该节点下发新的更新。"
			}
		case "save":
			node := relay.Node{ID: id, Name: collected(request, "name"), Address: collected(request, "address"), Region: collected(request, "region"), Enabled: request.PostForm.Has("enabled")}
			if pin := collected(request, "certSHA256"); pin != "" {
				node.CertSHA256 = &pin
			}
			var saved relay.Node
			saved, data.UsageKey, err = w.Relay.Register(ctx, node)
			data.UsageNode = id
			shouldCheck = err == nil && saved.Enabled
		case "provision-usage":
			data.UsageKey, err = w.Relay.ProvisionUsage(ctx, id)
			data.UsageNode = id
		case "enable", "disable":
			err = w.Relay.SetEnabled(ctx, id, action == "enable")
			shouldCheck = err == nil && action == "enable"
		case "delete":
			err = w.Relay.Delete(ctx, id)
		case "check":
			shouldCheck = true
		default:
			err = badInput("请选择中继操作")
		}
		if errors.Is(err, relay.ErrInvalidNode) {
			err = badInput("请检查节点名称、TLS 地址及 SHA‑256 证书指纹")
		}
		if errors.Is(err, relay.ErrUsageKeyConfigured) {
			err = badInput("中继不存在或已配置用量密钥")
		}
		if err != nil {
			w.fail(response, request, session, err)
			return
		}
		if shouldCheck {
			health, probeErr := w.Relay.Check(ctx, id)
			if action == "check" {
				if health.CheckedAt == 0 && probeErr != nil {
					w.fail(response, request, session, probeErr)
					return
				}
				if err := w.record(ctx, w.DB, session, request, "relay.check", id); err != nil {
					page.Problem = "已执行探测，审计写入失败。"
				} else if probeErr == nil && health.Version != "" {
					page.Message = "节点探测完成，运行版本为 " + health.Version + "。"
				}
			}
			if probeErr != nil && page.Problem == "" {
				page.Problem = "探测未通过，请查看节点状态。"
			}
		}
		if page.Problem == "" && page.Message == "" {
			page.Message = "中继操作已完成"
		}
	}
	keys, err := w.Relay.TicketKeys(ctx)
	if err != nil {
		w.fail(response, request, session, err)
		return
	}
	if len(keys) > 0 {
		data.CurrentKey = keys[0].KID
		var content strings.Builder
		for _, key := range keys {
			fmt.Fprintf(&content, "%s %s\n", key.KID, key.Pub)
		}
		data.KeyFile = content.String()
	}
	data.Rows, err = w.relayRows(ctx, data.CurrentKey)
	if err != nil {
		w.fail(response, request, session, err)
		return
	}
	if w.Relay.Updates != nil {
		catalog := w.Relay.Updates.Snapshot()
		data.Catalog = &catalog
		for i := range data.Rows {
			if protocol.IsNewerRelayVersion(catalog.Version, data.Rows[i].Version) {
				data.Rows[i].NewerVersion = catalog.Version
			}
		}
	}
	if editing := request.URL.Query().Get("id"); data.Super && editing != "" && request.Method == http.MethodGet {
		data.Form, err = w.Relay.Get(ctx, editing)
		if err != nil {
			w.fail(response, request, session, err)
			return
		}
		data.Editing = true
	}
	page.Data = data
	w.render(response, request, http.StatusOK, page)
}

func (w *Web) relayPackage(response http.ResponseWriter, request *http.Request, session *Session) {
	arch, artifact := request.PathValue("arch"), request.PathValue("artifact")
	if (arch != "amd64" && arch != "arm64") || (artifact != "program" && artifact != "image") {
		http.NotFound(response, request)
		return
	}
	if w.Relay.Updates == nil {
		w.errorPage(response, request, session, http.StatusServiceUnavailable, "管理端尚未配置中继程序更新源")
		return
	}
	open := w.Relay.Updates.OpenBootstrap
	if artifact == "image" {
		open = w.Relay.Updates.OpenBootstrapImage
	}
	file, size, metadata, err := open(arch)
	if err != nil {
		w.errorPage(response, request, session, http.StatusServiceUnavailable, "暂无可下载的已验证中继程序，请先同步发布版本")
		return
	}
	defer file.Close()
	name := fmt.Sprintf("quietdesk-relay-%s-linux-%s", metadata, arch)
	if artifact == "image" {
		name = protocol.RelayImageName(arch)
		response.Header().Set("X-QuietDesk-SHA256", metadata)
	}
	response.Header().Set("Content-Disposition", fmt.Sprintf(`attachment; filename="%s"`, name))
	serveCachedRelayFile(response, file, size)
}

func serveCachedRelayFile(response http.ResponseWriter, file io.Reader, size int64) {
	_ = http.NewResponseController(response).SetWriteDeadline(time.Now().Add(5 * time.Minute))
	response.Header().Set("Content-Type", "application/octet-stream")
	response.Header().Set("Content-Length", strconv.FormatInt(size, 10))
	_, _ = io.Copy(response, file)
}
