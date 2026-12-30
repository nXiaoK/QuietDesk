import Foundation
import QuietDeskCore

/// A reconnect or a different installation invalidates the old view.
struct WorkspaceAccountIdentity: Equatable {
    let account: UUID?
    let device: UUID?
    let phase: AccountPhase?
    let epoch: UInt64?

    @MainActor init(_ model: AccountModel) {
        account = model.snapshot?.account?.id
        device = model.snapshot?.device.uuid
        phase = model.snapshot?.phase
        epoch = model.snapshot?.directoryEpoch
    }
}

extension WorkspacePanels {
    func accountState(_ models: DeskModels) -> RPC.AccountState {
        let account = models.services.account
        let identity = WorkspaceAccountIdentity(account)
        if identity != accountIdentity {
            accountIdentity = identity
            notesTask?.cancel()
            notesTask = nil
            notes = []
            notesScope = nil
            newBookGroup = UUID()
            enrollmentVisible = false
            enrollmentExpiry = .distantPast
            message = nil
            problem = nil
            resetFields()
        }
        let state = account.snapshot
        let notices: [RPC.OptionName] = (state?.notices ?? []).map { notice in
            let text = notice.type == "officialAccountRequired"
                ? t("原账号资料已在本机隔离保留。请登录官方账号，旧设备 ID、信任与额度不会迁移。",
                    "Your previous account data is stored separately on this Mac. Sign in to QuietDesk again. Device IDs, trust and quotas do not transfer.")
                : notice.text
            return .init(id: rowID("accountNotice:" + notice.id), name: text)
        }
        // Wait for the kernel to classify saved state before offering an initial probe.
        let restoring = account.active && state == nil && account.transportError == nil
        var result = RPC.AccountState(busy: restoring || account.busy || notesTask != nil, unavailable: account.transportError != nil,
            error: account.transportError ?? account.actionError ?? state?.login.error?.message, notices: notices)
        guard !result.unavailable else { return result }
        guard let state, let profile = state.account, account.isLoggedIn else {
            result.login = accountLogin(account)
            return result
        }

        let live = state.phase == .loggedIn
        let peers: [RPC.AccountDevice] = state.devices.map { peer in
            let local = peer.isSelf || peer.uuid == state.device.uuid
            return .init(id: peer.uuid.uuidString, name: peer.name, nid: String(peer.nid), platform: peer.platform, local: local,
                         inspect: live && !local && peer.representedBy == nil ? models.desktop.peerID(peer, state) : nil)
        }
        let preferences: [RPC.TelemetrySetting] = AccountTelemetry.available(state).map {
            .init(kind: $0.kind == .connections ? .connections : .incidents, enabled: $0.enabled, canEnable: !models.host.hasInboundController)
        }
        let direct = RPC.AccountDirect(enabled: state.settings.accountDirect, confirm: state.settings.confirmAccountDirect)
        var signed = RPC.AccountProfile(name: profile.displayName.isEmpty ? profile.username : profile.displayName,
            server: state.server.url, device: state.device.name, nid: (try? AccountAddress(nid: state.device.nid))?.displayName,
            suspended: state.phase == .suspended, online: state.server.reachable, direct: live ? direct : nil, devices: peers, telemetry: preferences)
        if live {
            if enrollmentVisible, !account.busy, let link = account.enrollmentLink, link.expiresAt > Int64(Date().timeIntervalSince1970) {
                enrollmentExpiry = Date(timeIntervalSince1970: TimeInterval(link.expiresAt))
                let bits = ConnectionQRCode.encodeMatrix(Data(link.link.utf8)).map { matrix in
                    String(decoding: matrix.modules.map { $0 ? UInt8(49) : 48 }, as: UTF8.self)
                }
                signed.enrollment = .init(key: enrollmentID.uuidString, qr: bits, expires: link.expiresAt)
            }
            if let pending = account.pendingDevice, account.pendingCode != nil {
                let details = [pending.name, pending.platform, pending.model, pending.ip].filter { !$0.isEmpty }.joined(separator: " · ")
                signed.approval = .init(id: approvalID.uuidString, name: details)
            }
            let book = account.addressBook
            if book.available {
                let entries = accountBookRows(book, state).map { ref, title in
                    RPC.AccountGroup(id: rowID("book:" + ref.kind.rawValue + ref.id), entry: bookRecord(book, ref, title: title))
                }
                signed.book = .init(entries: entries, busy: false, issue: book.issue)
            }
            if let owner = AccountSessionNotes(state) {
                if notesScope != owner { notes = []; notesScope = owner }
                signed.notes = notes.compactMap { note in
                    guard let status = RPC.NoteStatus(rawValue: note.state) else { return nil }
                    return .init(id: noteKey(note), device: "\(note.deviceName) · \(note.deviceNid)", incoming: note.incoming,
                                 status: status, message: note.incoming && status != .delivered ? nil : note.body)
                }
            }
        }
        result.profile = signed
        return result
    }

    private func accountBookRows(_ book: AccountAddressBook, _ state: AccountStateSnapshot) -> [(AccountDeviceReference, String)] {
        var rows = book.groups.map { ($0.ref, $0.value.name ?? t("分组", "Group")) }
        for ref in book.pendingGroups + book.missingDevices(state.devices) {
            rows.append((ref, ref.kind == .group ? t("待同步分组", "Pending group") : t("不在当前目录的设备", "Device outside this directory")))
        }
        let version = book.editVersion(.init(.group, newBookGroup))
        if version.version != 0 || version.pending { newBookGroup = UUID() }
        rows.append((.init(.group, newBookGroup), t("新建分组", "New group")))
        return rows
    }

    func changeAccount(_ operation: RPC.Operation, _ models: DeskModels) throws {
        let account = models.services.account
        guard accountIdentity == WorkspaceAccountIdentity(account) else { throw RPC.Failure.stale }
        guard !account.busy, notesTask == nil else { throw RPC.Failure(code: "busy") }
        if case .accountAction(let request) = operation {
            if request.step == .retry, account.transportError != nil { account.retry(); return }
            if request.step == .dismissNotice {
                guard let notice = account.snapshot?.notices.first(where: { rowID("accountNotice:" + $0.id) == request.id }) else { throw RPC.Failure.stale }
                account.dismissNotice(notice.id)
                return
            }
        }
        guard account.transportError == nil else { throw RPC.Failure.stale }
        guard let state = account.snapshot, account.isLoggedIn, state.account != nil else {
            try changeLogin(operation, account)
            return
        }
        if case .accountAction(let input) = operation {
            switch input.step {
            case .web: account.openWeb(); return
            case .logout: account.logout(); return
            case .copyId:
                guard let nid = try? AccountAddress(nid: state.device.nid) else { throw RPC.Failure.stale }
                copy(nid.displayName)
                return
            default: break
            }
        }
        guard state.phase == .loggedIn else { throw RPC.Failure.stale }
        switch operation {
        case .accountAction(let input):
            switch input.step {
            case .createEnrollment:
                enrollmentID = UUID()
                enrollmentVisible = true
                account.createEnrollmentLink()
            case .copyEnrollment:
                guard enrollmentVisible, enrollmentID.uuidString == input.id, let link = account.enrollmentLink,
                      link.expiresAt > Int64(Date().timeIntervalSince1970) else { throw RPC.Failure.stale }
                copy(link.link)
            case .hideEnrollment: enrollmentVisible = false
            case .syncBook where account.addressBook.available: account.addressBook.sync()
            default: throw RPC.Failure.stale
            }
        case .setAccountDirect(let input):
            account.updateSettings(accountDirect: input.enabled, confirmAccountDirect: input.confirm)
        case .accountDevice(let input):
            guard let peer = state.devices.first(where: { $0.uuid.uuidString == input.id }) else { throw RPC.Failure.stale }
            switch input.step {
            case .rename:
                let name = (input.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, name.unicodeScalars.count <= 64, name.rangeOfCharacter(from: .controlCharacters) == nil else {
                    throw RPC.Failure.invalid("device-" + input.id, t("设备名称应为 1 至 64 个字符。", "Use 1 to 64 characters for the device name."))
                }
                account.rename(peer.uuid, to: name)
            case .remove:
                guard !peer.isSelf, peer.uuid != state.device.uuid else { throw RPC.Failure.stale }
                account.remove(peer.uuid)
            }
        case .lookupEnrollment(let input):
            guard account.pendingDevice == nil else { throw RPC.Failure.stale }
            let code = try enrollmentCode(input.code)
            approvalID = UUID()
            account.lookupDeviceCode(code)
        case .authorizeEnrollment(let input):
            guard input.id == approvalID.uuidString, account.pendingDevice != nil, account.pendingCode != nil else { throw RPC.Failure.stale }
            account.approveDeviceCode(input.approve)
        case .setTelemetry(let input):
            let kind: AccountTelemetry.Kind = input.kind == .connections ? .connections : .incidents
            guard let preference = AccountTelemetry(state, kind: kind), preference.enabled != input.enabled,
                  !input.enabled || !models.host.hasInboundController else { throw RPC.Failure.stale }
            account.updateTelemetry(preference, enabled: input.enabled, canEnable: { !models.host.hasInboundController })
        case .editBook(let input):
            let book = account.addressBook
            guard book.available, let ref = accountBookRows(book, state).first(where: { bookRecord(book, $0.0, title: "").key == input.key })?.0
            else { throw RPC.Failure.stale }
            try changeBook(input, book: book, ref: ref)
        case .sessionNote(let input): try changeNote(input, account)
        default: throw RPC.Failure.stale
        }
    }

    private func noteKey(_ note: AccountSessionNotes.Note) -> String {
        rowID("note:" + note.id + ":" + note.state + ":" + note.direction)
    }

    private func changeNote(_ input: RPC.NoteChange, _ account: AccountModel) throws {
        guard let scope = notesScope, scope == AccountSessionNotes(account.snapshot) else { throw RPC.Failure.stale }
        let note = notes.first { noteKey($0) == input.id }
        let action: AccountSessionNotes.Action
        var body: String?
        switch input.step {
        case .list where input.id == nil: action = .list
        case .send where note?.state == "allowed" && note?.incoming == false:
            let text = (input.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.utf8.count <= 2048 else {
                throw RPC.Failure.invalid("body-" + (input.id ?? ""), t("请输入不超过 2048 字节的留言。", "Enter a message of up to 2048 bytes."))
            }
            action = .send
            body = text
        case .open where note?.state == "pending" && note?.incoming == true: action = .open
        case .cancel where note?.state == "pending" || note?.state == "allowed": action = .cancel
        case .delete where note?.state == "delivered": action = .delete
        default: throw RPC.Failure.stale
        }
        let current = token
        notesTask = Task { [weak self] in
            defer { if !Task.isCancelled { self?.notesTask = nil } }
            do {
                let reply = try await scope.call(account.bridge, action: action, session: note?.id, body: body)
                guard !Task.isCancelled, current == self?.token, AccountSessionNotes(account.snapshot) == scope else { return }
                let rows = action == .list ? reply : try await scope.call(account.bridge, action: .list)
                guard !Task.isCancelled, current == self?.token, AccountSessionNotes(account.snapshot) == scope else { return }
                self?.notes = rows
            } catch { if !Task.isCancelled && current == self?.token { self?.problem = error.localizedDescription } }
        }
    }
}
