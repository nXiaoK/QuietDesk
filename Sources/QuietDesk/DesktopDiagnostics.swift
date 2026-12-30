import Foundation
import QuietDeskCore

extension WorkspacePanels {
    func benchmarkState(_ viewer: DeskModel, _ records: [ConnectionRecord]) -> RPC.BenchmarkState {
        let runner = benchmark ?? RouteQualityBenchmarkRunner(model: viewer)
        benchmark = runner
        let targets = records.map { RPC.OptionName(id: $0.id.uuidString, name: $0.displayName) }
        let routes = runner.results.map { item in
            let metrics = item.metrics
            let info = [item.evaluation?.summary, metrics?.finalRouteLabel].compactMap { $0 }.joined(separator: " · ")
            var route = RPC.BenchmarkRoute(id: rowID(item.id), name: benchmarkTitle(item.candidate, viewer),
                relay: item.candidate.kind.usesRelay, selected: item.isSelected, phase: .ready, note: info.isEmpty ? nil : info,
                rtt: metrics?.controlRTTMeanMilliseconds, fps: metrics?.averageFPS, mbps: metrics?.averageMegabits, connectable: true)
            switch item.status {
            case .pending: break
            case .connecting: route.phase = .connecting
            case .measuring(let elapsed, let duration):
                route.phase = .measuring
                route.elapsed = elapsed
                route.duration = duration
            case .completed: route.phase = .completed
            case .failed(let error): route.phase = .failed; route.note = error
            case .skipped: route.phase = .skipped
            }
            return route
        }
        return .init(kind: .session, target: runner.sourceRecord?.id.uuidString, title: runner.targetSummary, targets: targets,
                     running: runner.isRunning, durations: RouteBenchmarkDuration.allCases.map(\.rawValue),
                     duration: runner.duration.rawValue, finished: runner.completedOrFailedCount, routes: routes,
                     notes: runner.notes, telemetry: runner.liveTelemetrySummary, recommendation: runner.recommendation?.reason,
                     error: runner.errorMessage ?? runner.storageWarningMessage, archive: benchmarkArchive(runner, viewer))
    }

    private func benchmarkTitle(_ candidate: RouteBenchmarkCandidate, _ viewer: DeskModel) -> String {
        if !english { return candidate.displayTitle(relayNodeNames: viewer.relayNodeNames) }
        let mode: String
        switch candidate.kind {
        case .directUDP: return "Direct · UDP preferred"
        case .directTCP: return "Direct · TCP only"
        case .relayAutoPunch: mode = "UDP hole punching preferred"
        case .relayPureUDP: mode = "UDP only"
        case .relayPureTCP: mode = "TCP only"
        }
        guard let endpoint = candidate.relayEndpoint else { return "Relay · " + mode }
        return "Relay · " + RelayNodeNaming.fullTitle(for: endpoint, names: viewer.relayNodeNames) + " · " + mode
    }

    private func benchmarkFilters(_ runner: RouteQualityBenchmarkRunner) -> [(RPC.OptionName, RouteQualityBenchmarkRunner.HistoryScope)] {
        var options: [(RPC.OptionName, RouteQualityBenchmarkRunner.HistoryScope)] = [
            (.init(id: rowID("benchmarkAll"), name: t("全部设备", "All devices")), .allRecords)
        ]
        let descriptor = runner.currentTargetDescriptor
        if descriptor.hasIdentity {
            options.append((.init(id: rowID("benchmarkCurrent"), name: t("当前设备", "Current device") + " · " + descriptor.displayName), .currentTarget))
        }
        for target in runner.otherHistoricalTargets {
            let id = rowID("benchmarkTarget:" + String(describing: target))
            options.append((.init(id: id, name: target.displayName), .historicalTarget(target)))
        }
        return options
    }

    private func benchmarkArchive(_ runner: RouteQualityBenchmarkRunner, _ viewer: DeskModel) -> RPC.BenchmarkArchive? {
        guard !runner.allHistoryRuns.isEmpty else { return nil }
        let runs = runner.displayedHistoryRuns
        let options = benchmarkFilters(runner)
        let filter = options.first { $0.1 == runner.historyScope }?.0.id ?? options[0].0.id
        let offset = min(listOffset, max(0, (runs.count - 1) / 20 * 20))
        let revision = rowID(filter + String(offset) + runs.map(\.id.uuidString).joined())
        var summary = [String]()
        if let assessment = runner.displayedAssessment {
            summary = ["\(assessment.overallScore) / 100 · \(assessment.headline)", assessment.recommendationReason]
                + assessment.insights + assessment.routeSummaries.map(\.summary)
        }
        let results: [RPC.BenchmarkRun] = runs.dropFirst(offset).prefix(20).map { run in
            let entries = run.entries.map { benchmarkTitle($0.candidate, viewer) + " · " + ($0.evaluation?.summary ?? "—") }
            let title = run.target.displayName + (runner.lastSavedRunID == run.id ? t(" · 刚刚保存", " · Just saved") : "")
            return .init(id: run.id.uuidString, name: title, date: run.startedAt.formatted(), entries: entries, recommendation: run.recommendationReason)
        }
        return .init(scopes: options.map(\.0), filter: filter, everything: runner.historyScope == .allRecords, revision: revision,
                     total: runs.count, offset: offset, assessment: summary.filter { !$0.isEmpty }, results: results)
    }

    func changeBenchmark(_ operation: RPC.Operation, _ viewer: DeskModel,
                         connect: (RouteBenchmarkCandidate, ConnectionRecord?) -> Bool) throws {
        guard let runner = benchmark, case .benchmarkAction(let input) = operation else { throw RPC.Failure.stale }
        switch input.step {
        case .skip where runner.isRunning: runner.skipCurrentRoute(); return
        case .stop where runner.isRunning: runner.stopAll(); return
        case .filter:
            guard let choice = benchmarkFilters(runner).first(where: { $0.0.id == input.id }) else { throw RPC.Failure.stale }
            runner.historyScope = choice.1
            listOffset = 0
            return
        case .previous, .next, .deleteRun, .clearRuns:
            guard let archive = benchmarkArchive(runner, viewer), archive.revision == input.revision else { throw RPC.Failure.stale }
            switch input.step {
            case .previous where archive.offset > 0: listOffset = archive.offset - 20
            case .next where archive.offset + 20 < archive.total: listOffset = archive.offset + 20
            case .deleteRun where !runner.isRunning:
                guard let item = archive.results.first(where: { $0.id == input.id }), let id = UUID(uuidString: item.id) else { throw RPC.Failure.stale }
                runner.deleteHistoryRun(id)
            case .clearRuns where !runner.isRunning && archive.total > 0:
                if archive.everything { runner.clearAllHistory() } else { runner.clearDisplayedHistory() }
                listOffset = 0
            default: throw RPC.Failure.stale
            }
            return
        default: break
        }
        guard !runner.isRunning else { throw RPC.Failure(code: "busy") }
        switch input.step {
        case .prepare:
            let record = viewer.connections.first { $0.id.uuidString == input.id }
            guard input.id == nil || record != nil else { throw RPC.Failure.invalid("target", t("请重新选择设备。", "Select a current device.")) }
            benchmark = RouteQualityBenchmarkRunner(model: viewer, record: record)
            listOffset = 0
            resetFields()
        case .reload: runner.reloadPlan(); resetFields()
        case .selectAll: runner.selectAll()
        case .direct where runner.hasDirectCandidates: runner.selectDirectOnly()
        case .relay where runner.hasRelayCandidates: runner.selectRelayOnly()
        case .duration:
            guard let raw = input.value, let duration = RouteBenchmarkDuration(rawValue: raw) else {
                throw RPC.Failure.invalid("duration", t("请选择测试时长。", "Choose a test duration."))
            }
            runner.duration = duration
        case .select, .connect:
            guard let item = runner.results.first(where: { rowID($0.id) == input.id }) else { throw RPC.Failure.stale }
            if input.step == .select {
                guard let selected = input.selected else { throw RPC.Failure.stale }
                if selected != item.isSelected { runner.toggleSelection(item.id) }
            } else {
                guard connect(item.candidate, runner.resolveConnectionRecord(for: item.candidate)) else {
                    throw RPC.Failure.invalid("target", t("无法使用此线路，请检查设备和连接信息。", "Check the target and its connection details."))
                }
                dismiss()
            }
        case .start where runner.selectedCount > 0:
            if let source = runner.sourceRecord, !viewer.connections.contains(source) { throw RPC.Failure.stale }
            runner.start()
        default: throw RPC.Failure.stale
        }
    }
}
