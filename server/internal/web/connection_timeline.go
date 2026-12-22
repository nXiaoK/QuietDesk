package web

import (
	"fmt"
	"sort"
	"strings"

	"quietdesk/account/wire"
)

type connectionLogEvent struct {
	At                          uint64
	Event, Path, Reason, Detail string
}

func (e connectionLogEvent) Offset() string { return fmt.Sprintf("+%d.%03d s", e.At/1000, e.At%1000) }

type videoSummary struct {
	FramePath, Changes     string
	FrameAt, ProbeFailedAt *uint64
}

// Re-selecting P2P can preserve the DTLS stream without a new keyframe.
// Closing the pipe can also switch its destination back to the node.
// Show both events without presenting either as proof of video delivery.
func (row connectionReportRow) VideoSummary() videoSummary {
	var summary videoSummary
	for _, p := range row.Report.Peers {
		if p.Reason == 15 && (summary.ProbeFailedAt == nil || p.AtMS > *summary.ProbeFailedAt) {
			summary.ProbeFailedAt = &p.AtMS
		}
	}
	last := -1
	media := row.Report.Media
	for i, m := range media {
		if m.Phase == 2 && (last < 0 || m.AtMS >= media[last].AtMS) {
			last = i
		}
	}
	if last < 0 {
		return summary
	}
	frame := media[last]
	summary.FrameAt, summary.FramePath = &frame.AtMS, mediaTransport(frame)
	if frame.Path != 1 {
		return summary
	}
	var changes []connectionLogEvent
	for i, m := range media {
		if m.ConnectionID == frame.ConnectionID && m.Phase == 7 && m.Path == 1 &&
			(m.AtMS > frame.AtMS || m.AtMS == frame.AtMS && i > last) {
			changes = append(changes, connectionLogEvent{At: m.AtMS, Path: mediaTransport(m)})
		}
	}
	sort.SliceStable(changes, func(i, j int) bool { return changes[i].At < changes[j].At })
	var paths []string
	for _, change := range changes {
		paths = append(paths, change.Path+" ("+change.Offset()+")")
	}
	summary.Changes = strings.Join(paths, " → ")
	return summary
}

var mediaPhases = [...]string{"", "请求画面", "画面已切换", "放弃切换", "开始探测", "探测失败", "安排重试", "外层路径变化"}
var mediaReasons = [...]string{"", "首次启动", "画面恢复", "重试", "独立通道关闭", "中继握手超时", "无效数据报", "", "", "", "初始探测", "恢复探测", "探测超时", "探测失败", "心跳超时", "画面恢复超时", "连续交付中断", "传输代次耗尽"}
var mediaFailures = [...]string{"", "已取消", "对端终止", "交付失败", "等待超时", "解码失败", "不可用", "准备被拒绝"}
var peerReasons = [...]string{"", "尚未开始", "已关闭", "等待认证", "未协商", "无候选地址", "发送失败", "未收到回复", "仅收到对端探测", "未选定路径", "未确认路径", "直连已建立", "中继质量更好", "局域网访问受限", "直连已退出", "P2P 视频大小的数据包未通过验证"}

func codeText(table []string, code uint8) string {
	if int(code) >= len(table) {
		return fmt.Sprintf("代码 %d", code)
	}
	return table[code]
}

func mediaTransport(m wire.MediaTransition) string {
	switch {
	case m.Path == 3:
		return "共享 TCP"
	case m.Path == 2:
		return "TCP"
	case m.DirectPeer:
		return "P2P"
	case m.RelayedUDP:
		return "中继 UDP"
	default:
		return "UDP"
	}
}

func reportTimeline(r wire.ConnectionReport) []connectionLogEvent {
	var timeline []connectionLogEvent
	if r.ConnectedMS != nil {
		timeline = append(timeline, connectionLogEvent{At: *r.ConnectedMS, Event: "会话已接通"})
	}
	if r.FirstFrameMS != nil {
		timeline = append(timeline, connectionLogEvent{At: *r.FirstFrameMS, Event: "首帧"})
	}
	for _, p := range r.Peers {
		detail := ""
		if !p.StatusOnly {
			detail = fmt.Sprintf("候选 %d（IPv6 %d） · 发出 %d · 收到 %d · 直连回复 %d · 中继回复 %d", p.Targets, p.TargetsIPv6, p.ChecksSent, p.ChecksReceived, p.DirectReplies, p.RelayReplies)
			if p.Nomination {
				detail += " · 已提名"
			}
		}
		if p.PeerTrace > 0 {
			detail = strings.TrimPrefix(detail+fmt.Sprintf(" · 跟踪号 %d", p.PeerTrace), " · ")
		}
		timeline = append(timeline, connectionLogEvent{p.AtMS, "打洞状态", "P2P", codeText(peerReasons[:], p.Reason), detail})
	}
	for _, m := range r.Media {
		notes := []string{}
		if m.Epoch != 0 {
			notes = append(notes, fmt.Sprintf("代次 %d", m.Epoch))
		}
		for _, v := range []struct {
			name string
			ms   *uint32
		}{
			{"距心跳", m.PongAgeMS}, {"距画面", m.VideoAgeMS}, {"距解码", m.DecodeAgeMS}, {"距反馈", m.FeedbackAgeMS},
			{"距修复", m.RepairAgeMS}, {"距过期", m.ExpiredAgeMS}, {"重试等待", m.RetryMS},
		} {
			if v.ms != nil {
				notes = append(notes, fmt.Sprintf("%s %d ms", v.name, *v.ms))
			}
		}
		if m.LossPermille != nil {
			notes = append(notes, fmt.Sprintf("丢包 %.1f%%", float64(*m.LossPermille)/10))
		}
		if m.IncompleteRepair {
			notes = append(notes, "分片修复未完成")
		}
		if m.Picture != nil {
			if picture := formatPicture(*m.Picture); picture != "" {
				notes = append(notes, "事发时 "+picture)
			}
		}
		reason := codeText(mediaReasons[:], m.Cause)
		if m.Failure != 0 {
			reason = strings.TrimPrefix(reason+" · "+codeText(mediaFailures[:], m.Failure), " · ")
		}
		timeline = append(timeline, connectionLogEvent{m.AtMS, codeText(mediaPhases[:], m.Phase), mediaTransport(m), reason, strings.Join(notes, " · ")})
	}
	sort.SliceStable(timeline, func(i, j int) bool { return timeline[i].At < timeline[j].At })
	return timeline
}
