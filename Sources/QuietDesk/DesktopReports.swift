import AppKit
import QuietDeskCore

extension WorkspacePanels {
    func showAnonymousReport() {
        do {
            anonymousReport = try DiagnosticExportRecorder.snapshot(platform: .macOS).json()
            reportID = nil
            resetFields()
        } catch {
            problem = t("无法生成匿名报告。", "Could not generate the anonymous report.")
        }
    }

    func diagnostics(_ model: DeskModel) -> RPC.DiagnosticState {
        let history = model.trafficHistory
        let reports = model.connectionReportHistory.reports
        var state = RPC.DiagnosticState(reports: [], saving: pickerOpen, clearable: false, bootReports: false,
                                        error: model.connectionReportHistory.error ?? history.error)
        if let anonymousReport {
            state.preview = String(decoding: anonymousReport, as: UTF8.self)
        } else if let report = reports.first(where: { $0.id == reportID }) {
            state.detail = diagnosticDetail(report, names: model.relayNodeNames)
        } else {
            state.reports = reports.map {
                .init(id: $0.id.uuidString, name: $0.remoteName,
                      detail: "\($0.startedAt.formatted()) · \($0.endpointLabel) · \($0.reason)")
            }
            let records = history.records.map { ($0.endpoint.label, $0.totals, $0.lastSeen) }
            let legacy = history.legacyRecords.map { ($0.name, $0.totals, $0.lastSeen) }
            let rows = (records + legacy).sorted { $0.2 > $1.2 }
            let offset = min(listOffset, max(0, (rows.count - 1) / 50) * 50)
            state.addresses = .init(total: rows.count, offset: offset, rows: rows.dropFirst(offset).prefix(50).map {
                .init(name: $0.0 + " · " + $0.2.formatted(), sent: String($0.1.sentBytes), received: String($0.1.receivedBytes))
            })
        }
        return state
    }

    func changeDiagnostics(_ operation: RPC.Operation, _ model: DeskModel) throws {
        guard case .diagnostic(let request) = operation, !pickerOpen else { throw RPC.Failure.stale }
        let reports = model.connectionReportHistory.reports
        let report = reports.first { $0.id == reportID }
        let atRoot = report == nil && anonymousReport == nil
        switch request.step {
        case .list:
            reportID = nil
            anonymousReport = nil
            resetFields()
        case .preview where atRoot, .refresh where anonymousReport != nil: showAnonymousReport()
        case .details where atRoot, .remove where atRoot:
            guard let record = reports.first(where: { $0.id.uuidString == request.id }) else { throw RPC.Failure.stale }
            if request.step == .remove {
                model.connectionReportHistoryStore.delete(id: record.id)
            } else {
                reportID = record.id
                resetFields()
            }
        case .clear where atRoot && !reports.isEmpty: model.connectionReportHistoryStore.clearAll()
        case .next where atRoot, .previous where atRoot:
            let count = model.trafficHistory.records.count + model.trafficHistory.legacyRecords.count
            let offset = min(listOffset, max(0, (count - 1) / 50) * 50)
            let next = offset + (request.step == .next ? 50 : -50)
            guard next >= 0 && next < count else { throw RPC.Failure.stale }
            listOffset = next
        case .copy:
            guard let report, report.id.uuidString == request.id, anonymousReport == nil else { throw RPC.Failure.stale }
            let board = NSPasteboard.general
            board.prepareForNewContents(with: .currentHostOnly)
            if board.setString(report.plainTextSummary(), forType: .string) { message = t("已复制", "Copied") }
            else { problem = t("无法复制", "Copy failed") }
        case .exportJson:
            if let anonymousReport, request.id == nil {
                export("QuietDesk-Diagnostics.json", payload: anonymousReport)
            } else if let report, report.id.uuidString == request.id, anonymousReport == nil {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                export("QuietDesk-connection-\(report.id.uuidString).json", payload: try encoder.encode(report))
            } else { throw RPC.Failure.stale }
        default: throw RPC.Failure.stale
        }
    }

    private func export(_ name: String, payload: Data) {
        let instance = token
        let picker = NSSavePanel()
        picker.allowedContentTypes = [.json]
        picker.canCreateDirectories = true
        picker.nameFieldStringValue = name
        pickerOpen = true
        NSApp.activate(ignoringOtherApps: true)
        picker.begin { [weak self] response in
            guard let self else { return }
            pickerOpen = false
            guard token == instance, response == .OK, let url = picker.url else { return }
            do {
                try payload.write(to: url, options: .atomic)
                message = t("报告已导出。", "Report exported.")
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                problem = t("无法保存报告，请检查位置和写入权限。", "Check the save location and write permissions.")
            }
        }
    }

    private func diagnosticDetail(_ report: ConnectionDiagnosticReport, names: [String: String]) -> RPC.DiagnosticDetail {
        let context = [report.endpointLabel, report.startedAt.formatted() + " – " + report.endedAt.formatted(), report.reason]
        let fps = report.frameRate
        let traffic = report.traffic
        let paths: [(String, DiagnosticTrafficBucket)] = [
            (t("直连 TCP", "Direct TCP"), traffic.directTCP), (t("直连 UDP", "Direct UDP"), traffic.directUDP),
            (t("中继 TCP", "Relay TCP"), traffic.relayTCP), (t("中继 UDP", "Relay UDP"), traffic.relayUDP),
            (t("打洞 UDP", "Punched UDP"), traffic.punchedUDP)
        ]
        let channels = [(t("控制", "Control"), traffic.controlChannel), (t("视频", "Video"), traffic.videoChannel),
                        (t("批量数据", "Bulk"), traffic.bulkChannel)]
        func volumes(_ rows: [(String, DiagnosticTrafficBucket)]) -> [RPC.Volume] {
            rows.compactMap { name, usage in
                guard usage.totalBytes > 0 else { return nil }
                return .init(name: name, sent: String(usage.sentBytes), received: String(usage.receivedBytes))
            }
        }
        func metrics(_ quality: DiagnosticQuality, _ duration: TimeInterval) -> RPC.QualityMetrics {
            .init(duration: duration, bytes: String(quality.bytes), frames: quality.frames, fps: quality.frameRate.activeMeanFPS,
                  rtt: quality.roundTrip.mean, udp: quality.udpRoundTrip.mean, loss: quality.loss.mean.map { $0 * 100 },
                  throughput: quality.megabitsPerSecond)
        }
        let segments: [RPC.QualitySegment] = report.routes.map { entry in
            let route = entry.route
            let title = route.control.rawValue + " · " + route.media.rawValue
            let node = route.node.map { node in
                (try? RelayEndpoint(address: node)).map { RelayNodeNaming.fullTitle(for: $0, names: names) } ?? node
            }
            let detail = [node, route.selectionReason?.rawValue].compactMap { $0 }.joined(separator: " · ")
            return .init(name: title, detail: detail, metrics: metrics(entry.quality, entry.duration))
        }
        // TCP intervals have no UDP observations. Keep every missing observation absent.
        let samples: [RPC.TimelineSample] = report.timeline.map { interval in
            let path = Set(interval.routes.keys.map { $0.media.rawValue }).sorted().joined(separator: " / ")
            let quality = interval.quality
            return .init(start: interval.start, end: interval.end, path: path,
                         fps: quality.frameRate.activeMeanFPS, low: quality.frameRate.minimumActiveFPS,
                         high: quality.frameRate.maximumFPS, rtt: quality.roundTrip.mean, udp: quality.udpRoundTrip.mean,
                         loss: quality.loss.mean.map { $0 * 100 }, throughput: quality.megabitsPerSecond)
        }
        return .init(id: report.id.uuidString, name: report.remoteName.isEmpty ? t("远程连接", "Remote connection") : report.remoteName,
                     context: context.filter { !$0.isEmpty }.joined(separator: "\n"), timeline: samples,
                     overview: metrics(report.totals, report.duration), variation: fps.standardDeviationFPS,
                     low: fps.p10LowFPS, drops: fps.dropEvents, idle: fps.idleSeconds,
                     relayed: traffic.relayShareFraction.map { $0 * 100 }, saved: traffic.punchedSavedRelayFraction.map { $0 * 100 },
                     paths: volumes(paths), channels: volumes(channels), segments: segments)
    }
}
