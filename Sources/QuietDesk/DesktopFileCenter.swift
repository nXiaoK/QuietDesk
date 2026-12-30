import Foundation
import QuietDeskCore

extension WorkspacePanels {
    func safeFileSession(_ models: DeskModels) -> FileTransferWindowSession? {
        guard let id = fileSession, let session = models.fileTransfers.session(id),
              session.target.recoveryOwner == nil || session.target.recoveryOwner == models.services.account.fileTransferHistoryOwner else { return nil }
        return session
    }

    private func sessionStatus(_ session: FileTransferWindowSession) -> String {
        if let warning = session.recoveryError { return warning }
        switch session.connection {
        case .connecting: return t("正在连接", "Connecting")
        case .awaitingApproval: return t("等待接收端批准", "Waiting for approval")
        case .disconnected where session.isDistribution && !session.hasTasks: return t("分发已结束", "Distribution ended")
        default: return session.connectionLabel
        }
    }

    private func folderView(_ session: FileTransferWindowSession, _ side: FileTransferPane) -> RPC.FilePane {
        let browser = session.browser(side)
        let ready = !browser.busy && (side == .local || session.connection.ready)
        let locations = [RPC.OptionName(id: rowID("roots"), name: t("所有位置", "All locations"))] + browser.quickLocations.map {
            RPC.OptionName(id: rowID(browser.generation + $0.path), name: $0.name)
        }
        return .init(id: browser.generation, path: browser.path, count: browser.entries.count, busy: browser.busy,
                     warning: browser.error ?? session.finderDropErrors[side], truncated: browser.listing?.truncated == true,
                     up: ready && browser.canGoUp, back: ready && browser.canGoBack, refresh: ready,
                     create: ready && !browser.path.isEmpty && browser.error == nil, pick: false,
                     receive: session.canDrop(into: side, at: browser.path, finder: false), locations: locations)
    }

    private func detail(_ session: FileTransferWindowSession) -> RPC.FileSession {
        let distribution = session.isDistribution
        let drop = finderDrop.map { drop in
            RPC.ExternalDrop(id: drop.id, names: drop.urls.map(\.lastPathComponent),
                             local: session.canDrop(into: .local, at: session.local.path, finder: true),
                             remote: session.canDrop(into: .remote, at: session.remote.path, finder: true))
        }
        let price = session.trafficQuote.map { quote in
            RPC.TransferPrice(platform: quote.grant.platform, available: quote.available,
                              remaining: quote.platformDaily == "0" ? nil : quote.platformRemaining, threshold: quote.threshold)
        }
        return .init(id: session.id.uuidString, title: session.title, status: sessionStatus(session),
                     ready: session.connection.ready, distribution: distribution,
                     local: distribution ? nil : folderView(session, .local),
                     remote: distribution ? nil : folderView(session, .remote), drop: drop,
                     folder: session.localFolder?.path, mapped: session.mappedRemotePath, price: price, allowBatch: true)
    }

    func fileTask(_ item: FileTransferTaskItem) -> RPC.FileTask {
        let progress: RPC.FileProgress
        var failure: String?
        switch item.state {
        case .queued: progress = .queued
        case .preparing: progress = .preparing
        case .transferring: progress = .transferring
        case .interrupted: progress = .interrupted
        case .paused: progress = .paused
        case .cancelled: progress = .cancelled
        case .completed: progress = .completed
        case .failed(let reason): progress = .failed; failure = String(reason.prefix(2048))
        }
        var steps: [RPC.FileTaskStep] = []
        if !item.cancelling {
            if item.state.canStart { steps.append(.start) }
            if item.state.canPause { steps.append(.pause) }
            if item.state == .interrupted { steps.append(.recover) }
            steps.append(item.state.finished ? .remove : .cancel)
        }
        return .init(id: item.id.uuidString, name: item.name, upload: item.direction == .upload, progress: progress,
                     transferred: String(item.transferredBytes),
                     total: item.isDirectory && item.totalBytes == 0 && !item.state.finished ? nil : String(item.totalBytes),
                     speed: item.speedBytesPerSecond.isFinite && item.speedBytesPerSecond > 0 ? item.speedBytesPerSecond : nil,
                     problem: failure, source: item.state == .interrupted ? item.sourcePath : nil,
                     destination: item.state == .interrupted ? item.destinationDirectory : nil, steps: steps)
    }

    private func queue(_ session: FileTransferWindowSession) -> RPC.FileQueue {
        let count = session.tasks.count
        queueOffset = min(queueOffset, max(0, count - 1) / 32 * 32)
        return .init(count: count, offset: queueOffset,
                     tasks: session.tasks.dropFirst(queueOffset).prefix(32).map(fileTask))
    }

    func fileCenter(_ models: DeskModels) -> RPC.FileCenter {
        let manager = models.fileTransfers
        let account = models.services.account
        let host = models.host
        let owner = account.fileTransferHistoryOwner
        var view = RPC.FileCenter(targets: [], sessions: [], approvals: [], history: [], historyCount: 0, historyOffset: 0,
                                   queue: .init(count: 0, offset: 0, tasks: []), actions: [], busy: pickerOpen, warning: manager.historyError)
        if fileSession != nil {
            view.actions = [.center]
            guard let session = safeFileSession(models) else {
                view.warning = t("文件会话或账号已变化，请重新选择设备。", "The session or account changed. Choose the device again.")
                return view
            }
            view.session = detail(session)
            view.queue = queue(session)
            if !session.connection.ready && !session.isDistribution { view.actions.append(.reconnect) }
            if session.localFolder != nil && !session.isDistribution {
                if session.connection.ready && !session.remote.busy && session.remote.error == nil && !session.remote.path.isEmpty {
                    view.actions.append(.map)
                }
                if session.mappedRemotePath != nil {
                    if session.connection.ready && !session.remote.busy { view.actions.append(.goMapped) }
                    view.actions.append(.unmap)
                }
            }
            if session.tasks.contains(where: { $0.state.canStart }) { view.actions.append(.startAll) }
            if session.tasks.contains(where: { $0.state.canPause }) { view.actions.append(.pauseAll) }
            if session.hasTasks { view.actions.append(.cancelAll) }
            if session.tasks.contains(where: { $0.state.finished }) { view.actions.append(.clearFinished) }
            return view
        }
        for request in host.distributionApprovals {
            let folder = request.approvedPath ?? request.request.destination
            let steps: [RPC.FileTargetStep] = request.respond == nil ? [.revoke] : [.deny, folder == nil ? .pick : .approve]
            view.approvals.append(.init(id: request.id.uuidString,
                name: request.request.clientName.isEmpty ? t("已配对设备", "Paired device") : request.request.clientName,
                detail: "\(request.request.itemCount) · \(folder ?? "")", steps: steps))
        }
        for session in manager.sessions where session.target.recoveryOwner == nil || session.target.recoveryOwner == owner {
            let ongoing = session.tasks.lazy.filter { !$0.state.finished }.prefix(3).map(\.name)
            view.sessions.append(.init(id: session.id.uuidString, name: session.title,
                                       detail: ([sessionStatus(session)] + ongoing).joined(separator: " · "), steps: [.focus]))
        }
        let saved = models.arrangedConnections
        view.targets = saved.map { record in
            .init(id: models.desktop.savedID(record), name: record.displayName,
                  detail: ConnectionEntryPresentation.endpoint(record, relayNodeNames: models.viewer.relayNodeNames), steps: [.browse, .scoped])
        }
        if let state = account.snapshot, state.phase == .loggedIn {
            for peer in state.devices where !peer.isSelf && peer.representedBy == nil && peer.status == .connectable {
                view.targets.append(.init(id: models.desktop.peerID(peer, state), name: account.addressBook.title(peer),
                                          detail: "ID \(peer.nid)", steps: [.browse]))
            }
        }
        view.distribution = .init(folder: selectedFolder?.path, names: distributionSources.map(\.lastPathComponent),
                                  devices: saved.map { .init(id: models.desktop.savedID($0), name: $0.displayName) }, staged: true)
        view.actions = [.chooseScope, .chooseFolder]
        if selectedFolder != nil { view.actions.append(.pickSources) }
        if host.fileTransferSharedFolder != nil { view.actions.append(.clearFolder) }
        view.service = .init(enabled: host.hostFileTransferEnabled, accepting: host.fileTransferHosting,
                             limited: host.hostFileTransferRestrictedToReceivedFiles, folder: host.fileTransferSharedFolder?.path,
                             status: host.fileTransferHostingStatus)
        let history = manager.history.filter { $0.owner == nil || $0.owner == owner }
        view.historyCount = history.count
        historyOffset = min(historyOffset, max(0, history.count - 1) / 32 * 32)
        view.historyOffset = historyOffset
        view.history = history.dropFirst(historyOffset).prefix(32).map { record in
            let tasks = record.tasks.prefix(12).map { item in "\(item.name) · \(english ? fileTask(item).progress.rawValue : item.state.label)" }
            return .init(id: record.id.uuidString, name: record.title, detail: String(tasks.joined(separator: "\n").prefix(2048)),
                         steps: [.review, .remove])
        }
        return view
    }
}
