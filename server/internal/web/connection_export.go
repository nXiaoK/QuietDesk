package web

import (
	"encoding/csv"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
)

// Usernames and device names are editable by users. Keep spreadsheets from
// interpreting a leading formula, even after whitespace or a byte-order mark.
func reportCSVText(value string) string {
	trimmed := strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(value), "\ufeff"))
	if strings.ContainsAny(value, "\r\n\t") || trimmed != "" && strings.ContainsAny(trimmed[:1], "=+-@") {
		return "'" + value
	}
	return value
}

func reportMetric[T uint32 | uint64](value *T) string {
	if value == nil {
		return ""
	}
	return fmt.Sprint(*value)
}

func reportCSVRow(row connectionReportRow) []string {
	r := row.Report
	fields := []string{row.DetailID(), row.Start(), row.Received(), reportCSVText(row.Account), reportCSVText(row.Device), strconv.Itoa(row.NID),
		reportCSVText(row.Platform), r.Version, r.Role, r.Entry, r.Result, r.Reason, r.PeerPlatform, r.ControlRoute, r.MediaRoute,
		strconv.FormatBool(row.P2P), strconv.FormatBool(row.RelayUDP), strconv.FormatBool(row.TCP), fmt.Sprint(r.DurationMS),
		reportMetric(r.ConnectedMS), reportMetric(r.FirstFrameMS), reportMetric(r.RoundTripMS), r.Codec, fmt.Sprint(r.Width), fmt.Sprint(r.Height),
		fmt.Sprint(r.FPS), fmt.Sprint(r.VideoKbps), reportMetric(r.SentBytes), reportMetric(r.ReceivedBytes), fmt.Sprint(row.ConnectionID),
		fmt.Sprint(row.PeerTrace), fmt.Sprint(len(r.Media)), fmt.Sprint(len(r.Peers)), strconv.FormatBool(row.RelayAttempted)}
	video := row.VideoSummary()
	fields = append(fields, video.FramePath, reportMetric(video.FrameAt), video.Changes, reportMetric(video.ProbeFailedAt))
	fields = append(fields, r.Chroma)
	last := -1
	for i, m := range r.Media {
		if m.Disruption() && (last < 0 || m.AtMS >= r.Media[last].AtMS) {
			last = i
		}
	}
	if last >= 0 {
		m := r.Media[last]
		var picture string
		if m.Picture != nil {
			picture = formatPicture(*m.Picture)
		}
		fields = append(fields, picture, fmt.Sprint(m.AtMS), codeText(mediaReasons[:], m.Cause), reportMetric(m.PongAgeMS), reportMetric(m.VideoAgeMS))
	} else {
		fields = append(fields, "", "", "", "", "")
	}
	var paths []string
	for _, f := range row.P2PToTCP {
		paths = append(paths, f.Summary())
	}
	return append(fields, strings.Join(paths, " / "), reportMetric(video.RelayReplyMissingAt))
}

func (w *Web) exportConnectionReports(response http.ResponseWriter, r *http.Request, s *Session, f reportQuery, format string) {
	if format != "json" && format != "csv" {
		w.fail(response, r, s, badInput("请选择 CSV 或 JSON 格式"))
		return
	}
	const batchSize = 64
	ctx := r.Context()
	rows, err := w.reportRows(ctx, f, 0, batchSize, 0)
	if err != nil {
		w.fail(response, r, s, err)
		return
	}
	if f.id > 0 && len(rows) == 0 {
		w.errorPage(response, r, s, http.StatusNotFound, "诊断记录不存在或已到期")
		return
	}
	if err = w.record(ctx, w.DB, s, r, "admin.connection-reports.export", format); err != nil {
		w.fail(response, r, s, err)
		return
	}
	h := response.Header()
	h.Set("Content-Disposition", `attachment; filename="connection-reports.`+format+`"`)
	h.Set("X-Accel-Buffering", "no")
	var writer *csv.Writer
	if format == "csv" {
		h.Set("Content-Type", "text/csv; charset=utf-8")
		if _, err := io.WriteString(response, "\ufeff"); err != nil {
			return
		}
		writer = csv.NewWriter(response)
		if err := writer.Write([]string{"记录", "开始 UTC", "接收 UTC", "账号", "设备名称", "设备 ID", "平台", "版本", "角色", "入口", "结果", "原因", "对端平台", "控制线路", "视频线路", "P2P", "中继 UDP 已确认关键帧", "TCP", "时长 ms", "接通 ms", "首帧 ms", "往返 ms", "编码", "宽", "高", "目标帧率", "目标码率 kbps", "发送字节", "接收字节", "媒体跟踪号", "打洞跟踪号", "媒体事件数", "打洞事件数", "已尝试中继 UDP",
			"最后确认的关键帧路径", "关键帧确认偏移 ms", "之后的 UDP 路径变化", "最近一次 P2P 视频包验证失败偏移 ms",
			"最后上报的 HEVC 色度", "事发时画面配置", "最近一次超时或交付中断偏移 ms", "超时或交付中断原因", "事发时距心跳 ms", "事发时距画面 ms",
			"P2P 至 TCP 期间的中继 UDP", "最近一次恢复时缺少中继探测应答偏移 ms"}); err != nil {
			return
		}
	} else {
		h.Set("Content-Type", "application/json; charset=utf-8")
		if _, err := io.WriteString(response, "["); err != nil {
			return
		}
	}
	first := true
	for {
		for _, row := range rows {
			if writer != nil {
				if writer.Write(reportCSVRow(row)) != nil {
					return
				}
			} else {
				if !first {
					if _, err := io.WriteString(response, ","); err != nil {
						return
					}
				}
				if json.NewEncoder(response).Encode(row) != nil {
					return
				}
				first = false
			}
		}
		if writer != nil {
			writer.Flush()
			if writer.Error() != nil {
				return
			}
		}
		if len(rows) < batchSize {
			break
		}
		// Bound memory and release the database between batches. Stop the
		// stream on revoked access or a read error instead of silently truncating it.
		session, err := w.session(r)
		if err != nil || session == nil || session.SetupOnly || session.Account.ID != s.Account.ID || !allows(session.Account.Role, "admin") {
			panic(http.ErrAbortHandler)
		}
		rows, err = w.reportRows(ctx, f, rows[len(rows)-1].ID, batchSize, 0)
		if err != nil {
			panic(http.ErrAbortHandler)
		}
	}
	if writer == nil {
		_, _ = io.WriteString(response, "]\n")
	}
}
