package web

import (
	"strings"
	"testing"

	"quietdesk/account/wire"
)

func TestVideoSummaryKeepsKeyframeSeparateFromOuterChanges(t *testing.T) {
	var row connectionReportRow
	row.Report.Media = []wire.MediaTransition{
		{ConnectionID: 42, AtMS: 40, Phase: 7, Path: 1, RelayedUDP: true},
		{ConnectionID: 42, AtMS: 20, Phase: 7, Path: 1, DirectPeer: true},
		{ConnectionID: 72, AtMS: 30, Phase: 7, Path: 1},
		{ConnectionID: 42, AtMS: 9, Phase: 7, Path: 1, DirectPeer: true},
	}
	row.Report.Peers = []wire.PeerObservation{{AtMS: 38, Reason: 15}, {AtMS: 22, Reason: 15}}
	if frame := row.VideoSummary(); frame.FrameAt != nil || frame.Changes != "" {
		t.Fatal("outer path cannot confirm video")
	}
	row.Report.Media = append(row.Report.Media, wire.MediaTransition{ConnectionID: 42, AtMS: 10, Phase: 2, Path: 1, RelayedUDP: true})
	frame := row.VideoSummary()
	if frame.FrameAt == nil || *frame.FrameAt != 10 || frame.FramePath != "中继 UDP" || frame.ProbeFailedAt == nil || *frame.ProbeFailedAt != 38 {
		t.Fatal("wrong confirmation or failure", frame)
	}
	if frame.Changes != "P2P (+0.020 s) → 中继 UDP (+0.040 s)" || !strings.Contains(reportCSVRow(row)[36], frame.Changes) {
		t.Fatal("unrelated, unsorted or missing changes", frame.Changes)
	}
	row.Report.Media = append(row.Report.Media, wire.MediaTransition{ConnectionID: 42, AtMS: 32, Phase: 2, Path: 2})
	if frame := row.VideoSummary(); frame.FramePath != "TCP" || frame.Changes != "" {
		t.Fatal("outer UDP change relabelled a TCP stream", frame)
	}
}
