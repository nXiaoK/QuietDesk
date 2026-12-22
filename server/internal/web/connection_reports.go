package web

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"quietdesk/account/wire"
	"quietdesk/server/internal/config"
)

const connectionReportsPath = "/admin/connection-reports"

// Summary flags are cumulative and don't encode order. Match a later committed
// path on the same media connection, never a probe, retry or a separate dial.
// Only inspect the bounded timeline of rows with both summary flags.
const afterP2P = ` AND EXISTS (
    SELECT 1 FROM json_each(r.payload, '$.mediaTransitions') m
    GROUP BY json_extract(m.value,'$.connectionID')
    HAVING MIN(CASE WHEN json_extract(m.value,'$.phase') IN (2,7)
                     AND json_extract(m.value,'$.path')=1 AND json_extract(m.value,'$.directPeer')=1
                    THEN json_extract(m.value,'$.atMs') END)
         < MAX(CASE WHEN json_extract(m.value,'$.phase')=2 AND `
const confirmedAt = ` THEN json_extract(m.value,'$.atMs') END))`
const tcpAfterP2P = "r.p2p=1 AND r.tcp=1" + afterP2P + `json_extract(m.value,'$.path') IN (2,3)` + confirmedAt
const nodeAfterP2P = "r.p2p=1 AND r.relay_udp=1" + afterP2P + `json_extract(m.value,'$.path')=1
    AND json_extract(m.value,'$.relayedUDP')=1 AND COALESCE(json_extract(m.value,'$.directPeer'),0)=0` + confirmedAt

type connectionReportRow struct {
	ID             int64                 `json:"id"`
	ReceivedAt     int64                 `json:"receivedAt"`
	Account        string                `json:"account"`
	Device         string                `json:"device"`
	NID            int                   `json:"deviceID"`
	Platform       string                `json:"platform"`
	ConnectionID   uint32                `json:"connectionID,omitempty"`
	PeerTrace      uint32                `json:"peerTrace,omitempty"`
	P2P            bool                  `json:"p2p"`
	RelayUDP       bool                  `json:"relayUDP"`
	RelayAttempted bool                  `json:"relayUDPAttempted"`
	TCP            bool                  `json:"tcp"`
	P2PToTCP       []p2pFallback         `json:"p2pToTCP,omitempty"`
	Report         wire.ConnectionReport `json:"report"`
}

type connectionLogPage struct {
	Paging                                 pagination
	Rows                                   []connectionReportRow
	Detail                                 *connectionReportRow
	Timeline                               []connectionLogEvent
	RetainDays, Direct, Relay, TCP, Failed int
	Query                                  url.Values
}

type reportQuery struct {
	where   string
	args    []any
	id      int64
	filters url.Values
}

const reportJoin = ` FROM connection_reports r JOIN accounts a ON a.id=r.account_id
    JOIN devices d ON d.uuid=r.device_uuid AND d.account_id=r.account_id WHERE `

func parseReportQuery(q url.Values, cutoff int64) (reportQuery, error) {
	f := reportQuery{filters: url.Values{}, where: "r.received_at>?", args: []any{cutoff}}
	add := func(condition string, args ...any) { f.where += " AND " + condition; f.args = append(f.args, args...) }
	for _, field := range []string{"account", "device", "platform", "role", "result", "transport", "trace", "from", "to", "id"} {
		value := strings.TrimSpace(q.Get(field))
		if value == "" {
			continue
		}
		if len(value) > 160 {
			return f, badInput("筛选条件过长")
		}
		f.filters.Set(field, value)
		switch field {
		case "account":
			add("(a.username=? COLLATE NOCASE OR a.id=?)", value, value)
		case "device":
			nid := strings.NewReplacer(" ", "", "-", "").Replace(value)
			add("(d.nid=? OR instr(lower(d.name),lower(?))>0)", nid, value)
		case "platform":
			add("d.platform=?", value)
		case "role":
			add("r.role=?", value)
		case "result":
			add("r.result=?", value)
		case "transport":
			clause := map[string]string{
				"p2p": "r.p2p=1", "relayUDP": "r.relay_udp=1", "tcp": "r.tcp=1",
				"mixed": "r.p2p=1 AND r.tcp=1", "noP2P": "r.p2p=0",
				"p2pThenTCP": tcpAfterP2P, "p2pThenRelayUDP": nodeAfterP2P,
				"relayUnconfirmed":  "r.relay_attempted=1 AND r.relay_udp=0",
				"videoProbeFailed":  `EXISTS (SELECT 1 FROM json_each(r.payload, '$.peerObservations') o WHERE json_extract(o.value, '$.reason')=15)`,
				"relayReplyMissing": `EXISTS (SELECT 1 FROM json_each(r.payload, '$.peerObservations') o WHERE json_extract(o.value, '$.reason')=16)`,
			}[value]
			if clause == "" {
				return f, badInput("请选择有效的视频路径")
			}
			add(clause)
		case "trace":
			id, err := strconv.ParseUint(value, 10, 31)
			if err != nil || id == 0 {
				return f, badInput("跟踪号应为正整数")
			}
			add("(r.connection_id=? OR r.peer_trace=?)", id, id)
		case "from", "to":
			date, err := sessionDate(value)
			if err != nil {
				return f, err
			}
			if field == "from" {
				add("r.started_at>=?", date)
			} else {
				add("r.started_at<?", date+86400)
			}
		case "id":
			id, err := strconv.ParseInt(value, 10, 64)
			if err != nil || id < 1 {
				return f, badInput("诊断记录编号无效")
			}
			add("r.id=?", id)
			f.id = id
		}
	}
	if from, to := f.filters.Get("from"), f.filters.Get("to"); from != "" && to != "" && from > to {
		return f, badInput("起始日期应早于或等于结束日期")
	}
	return f, nil
}

func (w *Web) reportRows(ctx context.Context, f reportQuery, before int64, limit, offset int) ([]connectionReportRow, error) {
	query := `SELECT r.id,r.received_at,a.username,d.name,d.nid,d.platform,r.connection_id,r.peer_trace,r.p2p,r.relay_udp,r.tcp,r.relay_attempted,r.payload` + reportJoin + f.where
	args := append([]any(nil), f.args...)
	if before > 0 {
		query += " AND r.id<?"
		args = append(args, before)
	}
	rows, err := w.DB.QueryContext(ctx, query+" ORDER BY r.id DESC LIMIT ? OFFSET ?", append(args, limit, offset)...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	result := make([]connectionReportRow, 0, limit)
	for rows.Next() {
		var row connectionReportRow
		var payload []byte
		if err := rows.Scan(&row.ID, &row.ReceivedAt, &row.Account, &row.Device, &row.NID, &row.Platform, &row.ConnectionID, &row.PeerTrace, &row.P2P, &row.RelayUDP, &row.TCP, &row.RelayAttempted, &payload); err != nil {
			return nil, err
		}
		if err := json.Unmarshal(payload, &row.Report); err != nil {
			return nil, err
		}
		if row.P2P && row.TCP {
			row.P2PToTCP = p2pFallbacks(row.Report.Media)
		}
		result = append(result, row)
	}
	return result, rows.Err()
}

func (w *Web) connectionReports(response http.ResponseWriter, r *http.Request, s *Session) {
	ctx := r.Context()
	settings, err := config.Read(ctx, w.DB)
	if err != nil {
		w.fail(response, r, s, err)
		return
	}
	days := min(14, settings.ConnectionDays())
	q := r.URL.Query()
	f, err := parseReportQuery(q, w.Clock.Now().Unix()-int64(days)*86400)
	if err != nil {
		w.fail(response, r, s, err)
		return
	}
	if format := q.Get("format"); format != "" {
		w.exportConnectionReports(response, r, s, f, format)
		return
	}
	view := connectionLogPage{Query: f.filters, RetainDays: days, Paging: pageRequest(q)}
	var count int
	err = w.DB.QueryRowContext(ctx, `SELECT count(*),COALESCE(sum(r.p2p),0),COALESCE(sum(r.relay_udp),0),COALESCE(sum(r.tcp),0),
        COALESCE(sum(r.result IN ('failed','interrupted','denied')),0)`+reportJoin+f.where, f.args...).Scan(&count, &view.Direct, &view.Relay, &view.TCP, &view.Failed)
	if err != nil {
		w.fail(response, r, s, err)
		return
	}
	view.Paging.finish(connectionReportsPath, "条记录", count, f.filters)
	view.Rows, err = w.reportRows(ctx, f, 0, view.Paging.Size, view.Paging.offset())
	if err != nil {
		w.fail(response, r, s, err)
		return
	}
	title := "连接诊断"
	if f.id != 0 {
		if len(view.Rows) != 1 {
			w.errorPage(response, r, s, http.StatusNotFound, "诊断记录不存在或已到期")
			return
		}
		view.Detail = &view.Rows[0]
		view.Timeline = reportTimeline(view.Detail.Report)
		title = "连接诊断详情"
	}
	w.render(response, r, http.StatusOK, Page{View: "connection-reports", Title: title, Session: s, Data: view})
}

func (p connectionLogPage) Link(key, value string) string {
	q := p.Paging.query()
	q.Set("page", strconv.Itoa(p.Paging.Page))
	q.Del("id")
	if key != "" {
		q.Set(key, value)
	}
	return connectionReportsPath + "?" + q.Encode()
}

func (row connectionReportRow) DetailID() string { return strconv.FormatInt(row.ID, 10) }
func (row connectionReportRow) Start() string    { return reportDate(row.Report.StartedAt) }
func (row connectionReportRow) Received() string { return reportDate(row.ReceivedAt) }
func reportDate(seconds int64) string {
	return time.Unix(seconds, 0).UTC().Format("2006-01-02 15:04:05")
}
func (row connectionReportRow) Duration() string {
	return (time.Duration(row.Report.DurationMS) * time.Millisecond).String()
}
func (row connectionReportRow) Role() string {
	if row.Report.Role == "viewer" {
		return "主控"
	}
	return "被控"
}
func (row connectionReportRow) Result() string {
	return map[string]string{"connecting": "连接发起", "connected": "已接通", "failed": "失败", "interrupted": "中断", "denied": "拒绝", "cancelled": "取消", "ended": "已结束"}[row.Report.Result]
}
func (row connectionReportRow) Reason() string {
	return map[string]string{"normal": "正常结束", "unknown": "原因未知", "local": "本端结束", "remote": "对端结束", "network": "网络异常", "timeout": "超时", "unavailable": "不可用", "auth": "认证失败", "permission": "权限不足", "busy": "忙碌", "media": "媒体异常", "protocol": "协议错误", "internal": "内部错误", "cancelled": "已取消"}[row.Report.Reason]
}
func (row connectionReportRow) Route() string {
	return map[string]string{"direct": "直连", "relay": "中继", "tailnet": "组网", "unavailable": "待定"}[row.Report.ControlRoute]
}
func (row connectionReportRow) Entry() string {
	return map[string]string{
		"account": "账号设备", "id": "设备 ID", "manual": "手动连接", "lan": "局域网", "relay": "中继",
		"invite": "邀请", "assist": "临时协助", "incoming": "接入请求", "unattended": "无人值守", "browser": "浏览器",
	}[row.Report.Entry]
}
func (row connectionReportRow) LastMedia() string {
	return map[string]string{
		"negotiating": "协商中", "reconnecting": "重连中", "paused": "暂停", "udpTrial": "探测 UDP",
		"directCompatibleTCP": "直连共享 TCP", "relayCompatibleTCP": "中继共享 TCP", "tailnetCompatibleTCP": "组网共享 TCP",
		"directTCP": "直连 TCP", "relayTCP": "中继 TCP", "tailnetTCP": "组网 TCP",
		"directUDP": "直连 UDP", "relayUDP": "中继 UDP", "tailnetUDP": "组网 UDP", "punchedUDP": "P2P",
	}[row.Report.MediaRoute]
}
func (row connectionReportRow) Picture() string {
	return formatPicture(row.Report.ConnectionPicture)
}

func formatPicture(report wire.ConnectionPicture) string {
	var details []string
	if report.Width > 0 && report.Height > 0 {
		details = append(details, fmt.Sprintf("%d × %d", report.Width, report.Height))
	}
	if report.Codec != "" {
		codec := strings.ToUpper(report.Codec)
		switch report.Chroma {
		case "yuv444":
			codec += " 4:4:4"
		case "yuv420":
			codec += " 4:2:0"
		}
		details = append(details, codec)
	}
	if report.FPS != 0 {
		details = append(details, fmt.Sprintf("%d fps", report.FPS))
	}
	if report.VideoKbps != 0 {
		details = append(details, fmt.Sprintf("%d kbps", report.VideoKbps))
	}
	return strings.Join(details, " · ")
}

type connectionFilter struct {
	Field, Label string
	Options      []connectionOption
}
type connectionOption struct{ Value, Label string }

func (p connectionLogPage) Selects() []connectionFilter {
	return []connectionFilter{
		{"platform", "平台", []connectionOption{{"macos", "macOS"}, {"windows", "Windows"}, {"ios", "iOS / iPadOS"}, {"android", "Android"}, {"linux", "Linux"}}},
		{"role", "角色", []connectionOption{{"viewer", "主控"}, {"host", "被控"}}},
		{"result", "结果", []connectionOption{{"connecting", "连接发起"}, {"connected", "已接通"}, {"ended", "已结束"}, {"failed", "失败"}, {"interrupted", "中断"}, {"denied", "拒绝"}, {"cancelled", "取消"}}},
		{"transport", "路径记录", []connectionOption{
			{"p2p", "P2P"}, {"p2pThenRelayUDP", "P2P 后切至中继 UDP"}, {"p2pThenTCP", "P2P 后切至 TCP"},
			{"relayUDP", "中继 UDP 已确认关键帧"}, {"relayUnconfirmed", "中继 UDP 未确认关键帧"},
			{"relayReplyMissing", "恢复时缺少中继探测应答"}, {"videoProbeFailed", "P2P 视频包验证失败"},
			{"tcp", "TCP"}, {"mixed", "同时有 P2P 与 TCP"}, {"noP2P", "未记录 P2P"},
		}},
	}
}
