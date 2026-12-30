import Foundation
import QuietDeskCore

extension MobileViewerSession {
    var fileChannel: MobileFileChannel? {
        guard phase == .connected, !isBackgrounded, supportsClipboardSync, !requiresApplicationOnly,
              clipboardCoordinator != nil else { return nil }
        if let route = activeAccountRoute {
            guard MobileAccountMembership(account?.snapshot) == route.membership,
                  (try? MobileAccountManager.validate(account?.snapshot, membership: route.membership,
                                                      deviceID: route.target.uuid, offerID: route.offer?.id)) != nil else { return nil }
        }
        return .init(connection: mailbox.activeConnectionToken, attempt: attemptGeneration, authorization: fileAuthorization, path: sessionLink.path,
                     login: activeAccountRoute == nil ? nil : MobileHubScope(account?.snapshot), permission: sessionTools.snapshot)
    }

    public func sendFiles(_ urls: [URL]) {
        guard let channel = fileChannel, permitsSessionOperation(.filesToHost) else { return }
        Task { @MainActor [weak self] in
            do {
                let files = try await Task.detached { try MobileOutgoingFiles(copying: urls) }.value
                self?.sendFiles(files, channel: channel)
            } catch {
                self?.clipboardStatusMessage = error.localizedDescription
            }
        }
    }

    func sendFiles(_ files: MobileOutgoingFiles, channel: MobileFileChannel) {
        guard channel == fileChannel, permitsSessionOperation(.filesToHost) else {
            clipboardStatusMessage = QuietDeskText.text("连接或文件授权已变化，请重新选择。")
            return
        }
        beginFileReview(.send(files), on: channel)
    }

    func receivedFileOffer(_ offer: ClipboardFileOffer?) {
        if fileReview?.action.offer != nil { cancelFileReview() }
        pendingFileOffer = nil
        guard let offer else { return }
        guard let channel = fileChannel, permitsSessionOperation(.filesToViewer), fileReview == nil else {
            clipboardCoordinator?.respondToFileOffer(id: offer.id, accept: false)
            return
        }
        if channel.metered { beginFileReview(.receive(offer), on: channel) }
        else { pendingFileOffer = offer }
    }

    public func respondToFileOffer(accept: Bool) {
        guard let offer = pendingFileOffer else { return }
        pendingFileOffer = nil
        let allowed = accept && fileChannel?.metered == false && permitsSessionOperation(.filesToViewer)
        clipboardCoordinator?.respondToFileOffer(id: offer.id, accept: allowed)
    }

    private func beginFileReview(_ action: MobileFileReview.Action, on channel: MobileFileChannel) {
        guard fileReview == nil, pendingFileOffer == nil else {
            if let offer = action.offer { clipboardCoordinator?.respondToFileOffer(id: offer, accept: false) }
            clipboardStatusMessage = QuietDeskText.text("请先处理当前文件请求。")
            return
        }
        if !channel.metered {
            completeFileAction(action, channel: channel)
            return
        }
        fileReviewFailure = nil
        let review = MobileFileReview(channel: channel, action: action)
        fileReview = review
        readFilePolicy(review)
    }

    func invalidateFileAccess() {
        fileAuthorization &+= 1
        clipboardCoordinator?.invalidateFileApproval()
        cancelFileReview()
        respondToFileOffer(accept: false)
    }

    func cancelFileReview(message: String? = nil) {
        guard let current = fileReview else { return }
        fileReview = nil
        fileLookup?.cancel()
        fileLookup = nil
        if let offer = current.action.offer { clipboardCoordinator?.respondToFileOffer(id: offer, accept: false) }
        if let message {
            fileReviewFailure = message
            clipboardStatusMessage = message
        }
    }

    func confirmFileReview(_ decision: UUID) {
        guard var review = fileReview, review.decision == decision, !review.checking else { return }
        guard review.channel == fileChannel, permitsSessionOperation(review.action.permission) else {
            cancelFileReview(message: QuietDeskText.text("连接或文件授权已变化，请重新选择。"))
            return
        }
        let final = review.advance(decision)
        fileReview = review
        if final { readFilePolicy(review) }
    }

    private func readFilePolicy(_ review: MobileFileReview) {
        guard let login = review.channel.login, let account else {
            cancelFileReview(message: QuietDeskText.text("无法确认文件流量，请刷新后重试。"))
            return
        }
        fileLookup = Task { @MainActor [weak self] in
            do {
                let hub = try await login.request(account)
                guard !Task.isCancelled, let self, fileReview?.id == review.id else { return }
                fileLookup = nil
                guard review.channel == fileChannel, permitsSessionOperation(review.action.permission) else {
                    throw CancellationError()
                }
                let fresh = try MobileFileQuote(hub, path: review.channel.path, bytes: review.action.bytes)
                if let reviewed = review.quote {
                    guard fresh.samePolicy(as: reviewed), !fresh.requiresSecond || review.second else {
                        throw DeskError.invalid(QuietDeskText.text("流量设置已变化，请重新发起传输。"))
                    }
                    fileReview = nil
                    completeFileAction(review.action, channel: review.channel)
                } else {
                    fileReview?.present(fresh)
                }
            } catch {
                guard !Task.isCancelled, let self, fileReview?.id == review.id else { return }
                cancelFileReview(message: error is CancellationError
                    ? QuietDeskText.text("连接或文件授权已变化，请重新选择。") : error.localizedDescription)
            }
        }
    }

    private func completeFileAction(_ action: MobileFileReview.Action, channel: MobileFileChannel) {
        guard let clipboardCoordinator, channel == fileChannel, permitsSessionOperation(action.permission) else { return }
        switch action {
        case .receive(let offer):
            clipboardCoordinator.respondToFileOffer(id: offer.id, accept: true)
        case .send(let files):
            clipboardCoordinator.sendFiles(files, permits: permitsSessionOperation) { [weak self] success in
                guard !success else { return }
                Task { @MainActor [weak self] in
                    guard let self, mailbox.activeConnectionToken == channel.connection else { return }
                    clipboardStatusMessage = QuietDeskText.text(permitsSessionOperation(.filesToHost)
                        ? "文件发送未完成，请检查连接和对端接收状态" : "对端未授权发送文件")
                }
            }
        }
    }
}
