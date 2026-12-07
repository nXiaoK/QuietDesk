package web

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strings"

	"quietdesk/account/wire"
	protocol "quietdesk/relay"
	"quietdesk/server/internal/audit"
	"quietdesk/server/internal/config"
	"quietdesk/server/internal/relay"
)

type relayRow struct {
	relay.Node
	State, Command  string
	CheckCurrentKey bool
	BeatFresh       bool
	Usage           relay.DailyUsage
}

type relayPage struct {
	Rows                []relayRow
	Form                relay.Node
	Super, Editing      bool
	KeyFile, CurrentKey string
	UsageKey, UsageNode string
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
		rows = append(rows, relayRow{Node: node, State: node.State(now), BeatFresh: node.Beat.Fresh(now), CheckCurrentKey: node.Enabled && currentKey != "" && node.Health.SignerKID != currentKey,
			Command: command, Usage: usage})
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
		if !wire.ValidRelayNodeID(id) {
			w.fail(response, request, session, badInput("请输入有效的中继节点标识"))
			return
		}
		var err error
		shouldCheck := false
		switch action {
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
				}
			}
			if probeErr != nil && page.Problem == "" {
				page.Problem = "探测未通过，请查看节点状态。"
			}
		}
		if page.Problem == "" {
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
