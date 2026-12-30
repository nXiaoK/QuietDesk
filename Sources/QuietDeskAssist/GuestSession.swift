import Foundation
import QuietDeskCore

@MainActor
final class GuestSession: ObservableObject {
    struct Desktop {
        let hello: Hello
        let start: (@escaping (VideoPacket) -> Void, @escaping (String) -> Void) async throws -> Void
        let stop: () -> Void
        let input: (RemoteInput) throws -> Void
        let release: () -> Void
        let acknowledge: (UInt32) -> Void
    }

    @Published private(set) var running = false
    @Published private(set) var exiting = false
    @Published private(set) var status = "生成协助码，或输入技术员提供的协助码。"
    @Published private(set) var invitationCode: String?
    @Published private(set) var technician: String?
    private(set) var lastState = "ready"
    @Published private(set) var confirming = false
    @Published private(set) var windowOnly = false
    @Published private(set) var sharing = false
    @Published private(set) var controlling = false
    @Published private(set) var screenAllowed = false
    @Published private(set) var inputAllowed = false

    private let executable: URL
    private let screenPermission: () -> Bool
    private let inputPermission: () -> Bool
    private let prepareDesktop: () async throws -> Desktop
    private let prepareWindow: (ApprovedApplication?, @escaping (String) -> Void) async throws -> Desktop
    private let onExit: () -> Void
    private let clock = ContinuousClock()
    private var helper: GuestHelper?
    private var worker: Task<Void, Never>?
    private var expiryTimer: Task<Void, Never>?
    private var captureTask: Task<Void, Never>?
    private var selectionTask: Task<Void, Never>?
    private struct WindowSelection {
        let id = UUID()
        let technician: String?
        let launchedApp: Bool

        func matches(_ status: TemporaryAssistance.Status) -> Bool {
            // Older unbranded hosts can omit labels outside the confirmation step.
            if !launchedApp && status.state != "confirmation" {
                return status.technician.map { $0 == technician } ?? true
            }
            return status.technician == technician
        }
    }
    private var windowSelection: WindowSelection?
    private var lease: ContinuousClock.Instant?
    private var desktop: Desktop?
    private var host: TemporaryAssistanceHost?
    private var admitted = false
    private var choosingWindow = false
    private var pendingDecision: String?
    private var approvedLocally = false
    private var didShare = false

    init(executable: URL, screenPermission: @escaping () -> Bool, inputPermission: @escaping () -> Bool,
         prepareDesktop: @escaping () async throws -> Desktop,
         prepareWindow: @escaping (ApprovedApplication?, @escaping (String) -> Void) async throws -> Desktop,
         onExit: @escaping () -> Void) {
        self.executable = executable
        self.screenPermission = screenPermission
        self.inputPermission = inputPermission
        self.prepareDesktop = prepareDesktop
        self.prepareWindow = prepareWindow
        self.onExit = onExit
    }

    func start(code: String?) {
        start(.init(), code: code)
    }

    #if QUIETDESK_FIXTURE
    func start(server: String, code: String?) {
        start(.init(server: server), code: code)
    }
    #endif

    private func start(_ opening: GuestHelper.Open, code: String?) {
        guard !running, !exiting else { return }
        do {
            let helper = try GuestHelper(executable: executable)
            self.helper = helper
            lastState = "starting"
            running = true
            status = "正在连接账号服务器…"
            worker = Task {
                do { try await run(helper, opening: opening, code: code) }
                catch is CancellationError {}
                catch { if !Task.isCancelled { finish(error.localizedDescription) } }
            }
        } catch { status = "无法启动临时协助辅助程序" }
    }

    func decide(view: Bool) {
        guard confirming, !windowOnly else { return }
        refreshPermissions()
        guard !view || screenAllowed else { return }
        pendingDecision = view ? "view" : "deny"
        approvedLocally = view
        confirming = false
        status = "正在提交选择…"
    }

    func chooseWindow(opening app: ApprovedApplication? = nil) {
        guard confirming, !windowOnly else { return }
        if app != nil && technician?.isEmpty != false {
            finish("技术员身份无法核对，请重新发起协助")
            return
        }
        let selection = WindowSelection(technician: technician, launchedApp: app != nil)
        windowSelection = selection
        choosingWindow = true
        confirming = false
        status = app == nil ? "请在系统选择器中选择一个窗口。技术员只能观看这个窗口。"
            : "正在打开登记的 App。请在系统选择器中确认要共享的窗口。"
        selectionTask = Task {
            do {
                let selected = try await prepareWindow(app) { [weak self] reason in
                    guard let self, self.windowSelection?.id == selection.id else { return }
                    self.finish(reason)
                }
                guard !Task.isCancelled, windowSelection?.id == selection.id else { selected.stop(); return }
                desktop = selected
                windowOnly = true
                choosingWindow = false
                pendingDecision = "view"
                approvedLocally = true
                confirming = false
                status = "正在提交单窗口观看批准…"
            } catch {
                if !Task.isCancelled, windowSelection?.id == selection.id { finish(error.localizedDescription) }
            }
        }
    }

    func refreshPermissions() {
        screenAllowed = screenPermission()
        inputAllowed = inputPermission()
        if controlling && !inputAllowed { setControl(false) }
        if host != nil && !windowOnly && !screenAllowed { finish("屏幕录制权限已撤回") }
    }

    func toggleControl() {
        guard sharing, !windowOnly else { return }
        refreshPermissions()
        if sharing && inputAllowed { setControl(!controlling) }
    }

    func finish(_ message: String, exit: Bool = false) {
        let runningStateWasLive = running && ["starting", "waiting", "confirmation", "approved", "connected"].contains(lastState)
        windowSelection = nil
        host?.stop()
        host = nil
        captureTask?.cancel()
        captureTask = nil
        selectionTask?.cancel()
        selectionTask = nil
        desktop?.stop()
        desktop = nil
        expiryTimer?.cancel()
        expiryTimer = nil
        lease = nil
        worker?.cancel()
        worker = nil
        helper?.close()
        helper = nil
        running = false
        sharing = false
        controlling = false
        confirming = false
        choosingWindow = false
        windowOnly = false
        admitted = false
        pendingDecision = nil
        approvedLocally = false
        invitationCode = nil
        technician = nil
        if exit || runningStateWasLive { lastState = "ended" }
        status = message
        if (exit || didShare) && !exiting {
            exiting = true
            Task { [onExit] in
                try? await Task.sleep(for: exit ? .milliseconds(250) : .seconds(2))
                onExit()
            }
        }
    }

    private func run(_ helper: GuestHelper, opening: GuestHelper.Open, code: String?) async throws {
        let _: Bool = try await helper.request(opening)
        try Task.checkCancellation()
        let initial: TemporaryAssistance.Request
        if let code {
            initial = .init("claim", code: code)
        } else {
            initial = try await helper.request(GuestHelper.New())
        }
        var latest: TemporaryAssistance.Status
        do {
            latest = try await request(initial, helper: helper)
        } catch let error as GuestHelper.Failure where error.code == "network" {
            latest = try await request(initial, helper: helper)
        }
        invitationCode = latest.state == "waiting" ? initial.code : nil
        var reported = false
        var delay: Duration = .zero
        var approvalError: String?
        while !Task.isCancelled {
            refreshPermissions()
            try Task.checkCancellation()
            lastState = latest.state
            switch latest.state {
            case "waiting":
                status = "等待技术员领取邀请"
            case "confirmation":
                invitationCode = nil
                technician = latest.technician
                confirming = pendingDecision == nil && !choosingWindow
                if confirming {
                    status = approvalError ?? "请核对技术员身份，再选择共享范围。"
                }
            case "approved", "connected":
                guard approvedLocally else { throw DeskError.invalid("仍需在本机同意观看") }
                confirming = false
                if host == nil {
                    let sent = clock.now
                    let reply = try await request(.init("handoff", invite: latest.invite), helper: helper)
                    guard let route = reply.handoff else { finish(reply.endingMessage); return }
                    try renew(reply, sent: sent)
                    try await openHost(route)
                    status = "正在建立加密连接…"
                }
            default:
                finish(latest.endingMessage)
                return
            }

            try await clock.sleep(for: delay)
            let sent = clock.now
            let next: TemporaryAssistance.Request
            if let decision = pendingDecision {
                pendingDecision = nil
                if decision == "view", windowOnly {
                    // The system picker may have been open for several polling intervals.
                    let current = try await request(.init("status", invite: latest.invite), helper: helper)
                    guard current.state == "confirmation" else { finish(current.endingMessage); return }
                }
                next = .init("decide", invite: latest.invite, decision: decision)
            } else if admitted && !reported {
                next = .init("connected", invite: latest.invite)
            } else {
                next = .init("status", invite: latest.invite)
            }

            do {
                latest = try await request(next, helper: helper)
                if windowOnly, next.action == "decide", latest.state == "confirmation" {
                    throw DeskError.invalid("单窗口观看批准未生效，协助已结束")
                }
                if next.action == "decide" { approvalError = nil }
                delay = latest.pollInterval
                if latest.state == "connected" { reported = true }
                if lease != nil, latest.state == "approved" || latest.state == "connected" {
                    try renew(latest, sent: sent)
                }
            } catch let error as GuestHelper.Failure where error.code == "network" && lease != nil {
                delay = .seconds(1)
            } catch let error as GuestHelper.Failure where next.action == "decide" && next.decision == "view" {
                try Task.checkCancellation()
                if windowOnly || error.code == "assist_scope_unavailable" { throw error }
                // A relay provisioning failure leaves confirmation open on the service.
                approvalError = error.localizedDescription
                status = error.localizedDescription
                let retry = max(1, error.retryAfter ?? 2)
                try await clock.sleep(for: .seconds(retry))
                latest = try await request(.init("status", invite: latest.invite), helper: helper)
            }
        }
    }

    private func request(_ request: TemporaryAssistance.Request, helper: GuestHelper) async throws -> TemporaryAssistance.Status {
        try Task.checkCancellation()
        do {
            let response: TemporaryAssistance.Status = try await helper.request(request)
            try Task.checkCancellation()
            if let selection = windowSelection {
                if let invite = request.invite, response.invite != invite {
                    throw DeskError.invalid("窗口协助邀请已更换，请重新发起协助")
                }
                if ["confirmation", "approved", "connected"].contains(response.state), !selection.matches(response) {
                    throw DeskError.invalid("技术员已更换，请重新发起窗口协助")
                }
            }
            return response
        } catch let error as GuestHelper.Failure where error.code == "not_found" {
            throw DeskError.invalid("协助码已失效或已被领取，请获取新码")
        }
    }

    private func renew(_ status: TemporaryAssistance.Status, sent: ContinuousClock.Instant) throws {
        let proposed = try status.deadline(since: sent)
        let now = clock.now
        guard now < proposed, lease.map({ now < $0 }) ?? true, host?.renew(until: proposed) ?? true else {
            throw DeskError.invalid("临时协助授权已过期")
        }
        let deadline = max(lease ?? proposed, proposed)
        lease = deadline
        expiryTimer?.cancel()
        expiryTimer = Task { [weak self, clock] in
            do { try await clock.sleep(until: deadline) } catch { return }
            self?.finish("协助授权已过期，连接已关闭")
        }
    }

    private func openHost(_ route: TemporaryAssistance.Route) async throws {
        let desktop: Desktop
        if windowOnly {
            guard let selected = self.desktop else { throw DeskError.invalid("所选窗口已失效") }
            desktop = selected
        } else {
            desktop = try await prepareDesktop()
        }
        try Task.checkCancellation()
        guard (windowOnly || screenPermission()), let lease, clock.now < lease else {
            throw DeskError.invalid("录屏权限或协助授权已失效")
        }
        self.desktop = desktop
        let host = try TemporaryAssistanceHost(route: route, hello: desktop.hello, deadline: lease)
        self.host = host
        if !windowOnly {
            host.onInput = desktop.input
            host.onRelease = desktop.release
        }
        host.onAcknowledgement = desktop.acknowledge
        host.onEnd = { [weak self, weak host] reason in
            guard let self, let host, self.host === host else { return }
            self.finish(reason)
        }
        host.onAdmitted = { [weak self, weak host] in
            guard let self, let host, !self.admitted else { return }
            self.admitted = true
            self.didShare = true
            let send = host.frameSender()
            self.captureTask = Task {
                do {
                    try await desktop.start(send) { [weak self, weak host] message in
                        DispatchQueue.main.async {
                            if let self, let host, self.host === host { self.finish(message) }
                        }
                    }
                    try Task.checkCancellation()
                    self.sharing = true
                    self.status = self.windowOnly ? "正在共享所选窗口，仅观看" : "正在共享主屏幕"
                } catch is CancellationError {}
                catch { if !Task.isCancelled { self.finish(error.localizedDescription) } }
            }
        }
        host.start()
    }

    private func setControl(_ enabled: Bool) {
        do {
            try host?.setControl(enabled)
            controlling = enabled
        } catch { finish(error.localizedDescription) }
    }
}
