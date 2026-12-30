import Foundation
import QuietDeskCore

extension WorkspacePanels {
    func applyFileCommand(_ command: RPC.Operation, _ models: DeskModels) throws {
        guard !pickerOpen else { throw RPC.Failure(code: "busy") }
        let view = fileCenter(models)
        switch command {
        case .fileTarget(let target):
            try selectFileTarget(target, view, models)
        case .fileAction(let action) where view.actions.contains(action.step):
            try fileControl(action, models)
        case .fileService(let input) where view.service != nil:
            let host = models.host
            if host.fileTransferSharedFolder == nil { host.hostFileTransferRestrictedToReceivedFiles = input.limited }
            if input.enabled != host.hostFileTransferEnabled { host.hostFileTransferEnabled = input.enabled }
            let enabled = input.enabled && input.accepting
            if enabled != host.fileTransferHosting { host.setFileTransferHosting(enabled) }
            resetFields()
        case .distributeFiles(let input) where view.distribution != nil:
            let requested = Set(input.devices)
            let targets = models.arrangedConnections.filter { requested.contains(models.desktop.savedID($0)) }
            guard !distributionSources.isEmpty, let folder = selectedFolder, !targets.isEmpty, targets.count == input.devices.count,
                  targets.allSatisfy({ models.viewer.hasFileTransferPairing(for: $0) }) else {
                throw RPC.Failure.invalid("targets", t("请选择已配对的设备。", "Choose paired devices."))
            }
            guard let first = models.distributeFiles(distributionSources, folder: folder, records: targets).first else {
                throw RPC.Failure(code: "failed", message: t("无法创建分发任务。", "Could not start distribution."))
            }
            openFiles(models, session: first)
        case .filePage(let input):
            guard input.offset >= 0, input.offset % 32 == 0 else { throw RPC.Failure.stale }
            switch input.list {
            case .queue where input.offset < view.queue.count: queueOffset = input.offset
            case .history where input.offset < view.historyCount: historyOffset = input.offset
            default: throw RPC.Failure.stale
            }
        default:
            guard let session = safeFileSession(models), let current = view.session else { throw RPC.Failure.stale }
            switch command {
            case .browseFiles(let input) where !current.distribution:
                try moveFilePane(input, session, current)
            case .transferItems(let input) where !current.distribution:
                let from: FileTransferPane = input.side == .local ? .local : .remote
                let to: FileTransferPane = from == .local ? .remote : .local
                let source = session.browser(from), destination = session.browser(to)
                let paths = try source.selectedPaths(input.selection, directory: input.directory)
                let drag = FileTransferRowDrag(session: session.id, pane: from, directory: source.path, paths: paths)
                guard destination.generation == input.destination,
                      session.dropRows(drag, into: to, at: destination.path) else { throw RPC.Failure.stale }
                queueOffset = max(0, session.tasks.count - 1) / 32 * 32
            case .dropFiles(let input) where !current.distribution:
                guard let drop = finderDrop, drop.id == input.id else { throw RPC.Failure.stale }
                if let side = input.side {
                    let pane: FileTransferPane = side == .local ? .local : .remote
                    let browser = session.browser(pane)
                    guard browser.generation == input.directory, session.canDrop(into: pane, at: browser.path, finder: true) else {
                        throw RPC.Failure.stale
                    }
                    Task { await session.dropFinderFiles(drop.urls, into: pane, at: browser.path) }
                }
                finderDrop = nil
            case .fileTask(let input):
                guard let id = UUID(uuidString: input.id),
                      view.queue.tasks.contains(where: { $0.id == input.id && $0.steps.contains(input.step) }) else {
                    throw RPC.Failure.stale
                }
                switch input.step {
                case .start: session.start(id)
                case .pause: session.pause(id)
                case .recover: session.resumeInterrupted(id)
                case .cancel: session.cancel(id)
                case .remove: session.remove(id)
                }
            default: throw RPC.Failure.stale
            }
        }
    }

    private func moveFilePane(_ input: RPC.FileMove, _ session: FileTransferWindowSession, _ current: RPC.FileSession) throws {
        let pane: FileTransferPane = input.side == .local ? .local : .remote
        let state = session.browser(pane)
        guard let view = input.side == .local ? current.local : current.remote,
              view.id == input.directory, view.refresh else { throw RPC.Failure.stale }
        switch input.action {
        case .back where view.back: session.goBack(pane)
        case .up where view.up: session.goUp(pane)
        case .refresh: session.refresh(pane)
        case .enter:
            guard let index = input.index, state.entries.indices.contains(index),
                  state.entries[index].kind != .file, state.error == nil else { throw RPC.Failure.stale }
            session.navigate(pane, to: state.entries[index].path)
        case .location:
            guard let index = view.locations.firstIndex(where: { $0.id == input.location }) else { throw RPC.Failure.stale }
            session.navigate(pane, to: index == 0 ? "" : state.quickLocations[index - 1].path)
        case .create where view.create:
            guard let name = input.name, (try? FileTransferPath.validateName(name)) != nil else {
                throw RPC.Failure.invalid("folder", t("文件夹名称无效。", "Invalid folder name."))
            }
            session.createFolder(pane, name: name)
        default: throw RPC.Failure.stale
        }
    }

    private func selectFileTarget(_ target: RPC.FileFocus, _ view: RPC.FileCenter, _ models: DeskModels) throws {
        let rows = view.targets + view.sessions + view.approvals + view.history
        guard rows.contains(where: { $0.id == target.id && $0.steps.contains(target.step) }) else { throw RPC.Failure.stale }
        let manager = models.fileTransfers, host = models.host
        let account = models.services.account, viewer = models.viewer
        switch target.step {
        case .resume: throw RPC.Failure.stale // Restored Mac tasks require a review session.
        case .browse, .scoped:
            if let record = models.arrangedConnections.first(where: { models.desktop.savedID($0) == target.id }) {
                if target.step == .scoped {
                    guard viewer.hasFileTransferPairing(for: record) else {
                        throw RPC.Failure.invalid("target", t("请选择已配对的本机记录。", "Choose a paired local device."))
                    }
                    chooseFiles { [self] folders in
                        guard viewer.connections.contains(record) else { throw RPC.Failure.stale }
                        models.openScopedFileTransfer(record, folder: folders[0])
                        consumeFileError(models)
                    }
                } else if !models.canOpenFileTransferWithoutPrompt(record) {
                    inspect(target.id)
                    message = t("请填写配对码后选择传输文件。", "Enter the pairing code and choose Transfer files.")
                } else { models.openFileTransfer(record) }
            } else if target.step == .browse, let state = account.snapshot, state.phase == .loggedIn,
                      let peer = state.devices.first(where: { !$0.isSelf && $0.representedBy == nil && $0.status == .connectable && models.desktop.peerID($0, state) == target.id }) {
                models.openFileTransfer(peer)
            } else { throw RPC.Failure.stale }
            consumeFileError(models)
        case .focus:
            guard let item = manager.session(UUID(uuidString: target.id)) else { throw RPC.Failure.stale }
            openFiles(models, session: manager.focus(item))
        case .review, .remove:
            guard let item = manager.history.first(where: { $0.id.uuidString == target.id }) else { throw RPC.Failure.stale }
            if target.step == .remove { manager.removeHistory(item.id); return }
            guard let restored = models.reviewFileTransfer(item) else {
                throw RPC.Failure(code: "failed", message: t("无法核对此设备的身份。", "Could not verify this device."))
            }
            openFiles(models, session: restored)
        case .deny, .approve, .pick, .revoke:
            guard let item = host.distributionApprovals.first(where: { $0.id.uuidString == target.id }) else { throw RPC.Failure.stale }
            let id = item.id
            switch target.step {
            case .deny: host.respondToDistribution(id, path: nil)
            case .approve where item.request.destination != nil: host.respondToDistribution(id, path: item.request.destination)
            case .pick:
                chooseFiles { folders in
                    guard host.distributionApprovals.contains(where: { $0.id == id && $0.respond != nil && $0.request.destination == nil }) else {
                        throw RPC.Failure.stale
                    }
                    host.respondToDistribution(id, path: folders[0].path)
                }
            case .revoke: host.revokeDistribution(id)
            default: throw RPC.Failure.stale
            }
        }
    }

    private func fileControl(_ request: RPC.FileControl, _ models: DeskModels) throws {
        let host = models.host
        switch request.step {
        case .center: openFiles(models, session: nil)
        case .chooseFolder: chooseFiles { host.setFileTransferSharedFolder($0[0]) }
        case .clearFolder: host.setFileTransferSharedFolder(nil)
        case .chooseScope: chooseFiles { [self] folders in selectedFolder = folders[0]; distributionSources = [] }
        case .pickSources:
            guard let folder = selectedFolder else { throw RPC.Failure.stale }
            chooseFiles(directory: folder, multiple: true, files: true) { [self] sources in
                let prefix = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
                guard sources.count <= 1_000, sources.allSatisfy({ $0.path.hasPrefix(prefix) && $0 != folder }) else {
                    throw RPC.Failure.invalid("sources", t("请选择范围内的项目，最多 1000 项。", "Choose up to 1,000 items inside the folder."))
                }
                distributionSources = sources
            }
        default:
            guard let session = safeFileSession(models) else { throw RPC.Failure.stale }
            switch request.step {
            case .reconnect: session.reconnect()
            case .startAll: session.startAll()
            case .pauseAll: session.pauseAll()
            case .cancelAll: session.cancelAll()
            case .clearFinished: session.clearFinished()
            case .map, .goMapped, .unmap:
                guard session.local.generation == request.local, session.remote.generation == request.remote else { throw RPC.Failure.stale }
                if request.step == .map { session.saveMapping() }
                else if request.step == .unmap { session.clearMapping() }
                else if let path = session.mappedRemotePath { session.navigate(.remote, to: path) }
            default: throw RPC.Failure.stale
            }
        }
    }
}
