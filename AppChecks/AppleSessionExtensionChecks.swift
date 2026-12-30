import Foundation
import QuietDeskCore

@main
struct AppleSessionExtensionChecks {
    private final class CallbackLifetime {}

    private struct Failure: Error {
        let message: String
    }

    private static func check(_ passed: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try passed() else { throw Failure(message: message) }
    }

    @MainActor
    static func main() throws {
        // Reuse a framed message in this fixture. Production registers the legacy control subscription.
        let sample = Message(.controlStatus, Data())
        var allowed = AppleSessionExtensions.Consent(hostAllows: true, viewerAllows: true)
        var firstCalls = 0
        var secondCalls = 0
        var endCalls = 0
        let first = AppleSessionExtensions()
        let second = AppleSessionExtensions()
        weak var lifetime: CallbackLifetime?
        do {
            let ownedByHandler = CallbackLifetime()
            lifetime = ownedByHandler
            first.register(.controlStatus, requiring: .textChat, consent: { allowed }, onEnd: { endCalls += 1 }) { _ in
                withExtendedLifetime(ownedByHandler) { firstCalls += 1 }
            }
        }
        try check(lifetime != nil, "Registration did not retain its callback")
        second.register(.controlStatus, requiring: .textChat, consent: {
            .init(hostAllows: true, viewerAllows: true)
        }) { _ in secondCalls += 1 }
        let viewer = AppleSessionExtensions()
        viewer.register(.controlStatus, requiring: .textChat, consent: {
            .init(hostAllows: true, viewerAllows: true)
        }) { _ in }
        guard let offer = viewer.beginViewer(hostAdvertised: true) else {
            throw Failure(message: "Viewer did not offer its registered capability")
        }

        first.beginHost(advertised: true)
        second.beginHost(advertised: true)
        func negotiate(_ connection: AppleSessionExtensions) throws -> Message {
            var reply: Message?
            try check(connection.receive(offer, reply: { reply = $0 }), "Offer did not reach connection")
            guard let reply else { throw Failure(message: "Host did not reply") }
            return reply
        }
        func deliver(_ connection: AppleSessionExtensions) throws {
            try check(connection.receive(sample, reply: { _ in }), "Registered packet fell through")
        }

        try deliver(first)
        try check(firstCalls == 0, "Handler ran before agreement")
        let reply = try negotiate(first)
        try check(viewer.receive(reply, reply: { _ in }), "Viewer did not accept host agreement")
        try deliver(first)
        try deliver(second)
        try check(firstCalls == 1 && secondCalls == 0, "Agreement crossed connections")

        _ = try negotiate(second)
        allowed.hostAllows = false
        try deliver(first)
        try deliver(second)
        try check(firstCalls == 1 && secondCalls == 1, "Host withdrawal failed or affected the other connection")
        allowed.hostAllows = true
        allowed.viewerAllows = false
        try deliver(first)
        try check(firstCalls == 1, "Viewer withdrawal did not take effect")
        allowed.viewerAllows = true

        first.end()
        first.end()
        try check(lifetime == nil, "Ended connection retained its callback")
        try deliver(first)
        try deliver(second)
        try check(endCalls == 1 && firstCalls == 1 && secondCalls == 2, "End ran twice or a stale callback ran")

        let reconnected = AppleSessionExtensions()
        reconnected.register(.controlStatus, requiring: .textChat, consent: { allowed }) { _ in firstCalls += 1 }
        reconnected.beginHost(advertised: true)
        try deliver(reconnected)
        try check(firstCalls == 1, "Reconnect reused old agreement")
        _ = try negotiate(reconnected)
        try deliver(reconnected)
        try check(firstCalls == 2, "New agreement did not enable the handler")

        let legacy = AppleSessionExtensions()
        var legacyCalls = 0
        legacy.registerLegacy(.controlStatus) { _ in legacyCalls += 1 }
        try check(legacy.beginViewer(hostAdvertised: false) == nil, "Old host received an offer")
        try deliver(legacy)
        try check(legacyCalls == 1, "Legacy control status depended on the new negotiation")
        try check(!legacy.receive(Message(.clipboard, Data()), reply: { _ in }), "Legacy clipboard lost fallback")
        try checkPermissionSnapshotDispatch()
        try checkApplicationPicker()
        try checkApplicationOnly()
        print("Apple session extensions passed: agreement, two connections, live withdrawal, teardown, reconnect, legacy, permission snapshots")
    }

    @MainActor
    private static func checkApplicationOnly() throws {
        for requested in [false, true] {
            let viewer = AppleSessionExtensions()
            let apps = RemoteApplicationViewer()
            var sent = [Message]()
            apps.register(in: viewer, send: { sent.append($0) }, canSwitch: { true }, canLaunch: { true },
                          onTimeout: { fatalError("Unexpected timeout") }, change: { _ in })
            let relay = UUID()
            let hello = Hello.applicationPicker(name: "Fixture", settings: .init(), canControl: true,
                                                 deviceID: nil, relayDeviceID: relay)
            try apps.configure(hello: hello, requested: requested)
            try check(hello.relayDeviceID == relay && hello.relayTransportV1 == true, "Missing relay identity")
            try check(apps.needsSelection && apps.scoped && apps.blocksInput && !apps.allowsInputSourceSwitch, "Initial picker exposed a desktop")
            guard let offer = viewer.beginViewer(hostAdvertised: true, outbound: [.sessionPermissions]) else {
                throw Failure(message: "Missing app-only offer")
            }
            var host = SessionCapabilities.host(local: [.remoteApplication, .sessionPermissions, .applicationOnly])
            guard let reply = try host.receive(offer.payload) else { throw Failure(message: "Missing agreement") }
            _ = try viewer.receive(reply, reply: { _ in })
            try apps.validateAgreement()
            apps.permissionsChanged(mayView: true)
            apps.refresh()
            let list = try RemoteApplicationRequest.read(sent[0].payload)
            let app = RemoteApplication(name: "Fixture", key: String(repeating: "a", count: 32),
                                        windows: [.init(title: "Window")])
            func deliver(_ response: RemoteApplicationResponse) throws {
                try check(viewer.receive(response.message(), reply: { _ in }), "Unrouted app-only response")
            }
            try deliver(.catalog([app], id: list.id))
            apps.select(app)
            let request = try RemoteApplicationRequest.read(sent[1].payload)
            let selected = RemoteApplicationSelection(name: app.name, windowTitle: nil, focused: true)
            try deliver(.state(selected, id: request.id))
            try check(!apps.needsSelection && apps.blocksInput && !apps.allowsInputSourceSwitch, "Selection alone was enough to inject")
            apps.presented()
            try check(apps.allowsInputSourceSwitch, "Ready app blocked input source selection")
            try deliver(.state(.init(epoch: selected.epoch, name: app.name, windowTitle: nil, focused: false), id: nil))
            try check(!apps.allowsInputSourceSwitch, "Background app accepted input source selection")
            try deliver(.state(selected, id: nil))
            try check(apps.allowsInputSourceSwitch, "Restoring focus did not restore input source selection")
            apps.desktop()
            try check(!apps.blocksInput && apps.scoped && sent.count == 2, "Sent a desktop request")
            let second = RemoteApplication(name: "Second", key: String(repeating: "b", count: 32),
                                           windows: [.init(title: "Conversation")])
            func lastRequest() throws -> RemoteApplicationRequest {
                try RemoteApplicationRequest.read(sent.last!.payload)
            }
            apps.refresh()
            try deliver(.catalog([second], id: lastRequest().id))
            apps.dismiss()
            try check(lastRequest().operation == .dismiss && apps.selection == selected && !apps.blocksInput,
                      "Cancelling a switch ended the current app")
            apps.refresh()
            try deliver(.catalog([second], id: lastRequest().id))
            apps.select(second, window: second.windows[0])
            try check(apps.blocksInput && lastRequest().windowID == second.windows[0].id, "Switch did not isolate input")
            try deliver(.failure("Unavailable", id: lastRequest().id))
            try check(!apps.blocksInput && apps.selection == selected && apps.applicationOnly, "Failed switch lost the original app")
            apps.select(second, window: second.windows[0])
            let replacement = RemoteApplicationSelection(name: second.name, windowTitle: second.windows[0].title, focused: true)
            try deliver(.state(replacement, id: lastRequest().id))
            try deliver(.state(selected, id: request.id))
            try check(apps.selection == replacement && apps.waitingForFrame && apps.blocksInput, "Stale selection or premature input")
            apps.presented()
            let count = sent.count
            apps.desktop()
            try check(!apps.blocksInput && apps.selection?.epoch != selected.epoch && sent.count == count,
                      "Switch lost its new input binding or opened desktop access")
            do {
                try deliver(.state(nil, id: UUID()))
                throw Failure(message: "Accepted desktop in app-only session")
            } catch is DeskError {}
            viewer.end()
            try check(!apps.applicationOnly && !apps.scoped && !apps.available, "App-only mode survived teardown")
        }
        print("PASS requested and host-enforced app picker, relay identity, first frame and desktop refusal")
    }

    @MainActor
    private static func checkApplicationPicker() throws {
        typealias Response = RemoteApplicationResponse
        let suite = "local.quietdesk.synthetic.remote-apps.\(UUID())"
        guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(message: "Missing fixture defaults") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let viewer = AppleSessionExtensions()
        let apps = RemoteApplicationViewer(defaults: defaults)
        var sent = [Message]()
        var launch = false
        var transitions = [RemoteApplicationViewer.Change]()
        apps.register(in: viewer, send: { sent.append($0) }, canSwitch: { true }, canLaunch: { launch },
                      onTimeout: { fatalError("Unexpected timeout") }, change: { transitions.append($0) })
        apps.permissionsChanged(mayView: true)
        apps.refresh()
        try check(!apps.available && sent.isEmpty, "Unnegotiated listing")
        guard let offer = viewer.beginViewer(hostAdvertised: true, outbound: [.sessionPermissions]) else {
            throw Failure(message: "Missing viewer offer")
        }
        var host = SessionCapabilities.host(local: [.remoteApplication, .sessionPermissions])
        guard let reply = try host.receive(offer.payload) else { throw Failure(message: "Missing agreement") }
        _ = try viewer.receive(reply, reply: { _ in })
        let hostID = UUID()
        apps.identifyHost(hostID)
        apps.permissionsChanged(mayView: true)
        let window = RemoteApplication.Window(title: "Synthetic window")
        let app = RemoteApplication(name: "Fixture", key: String(repeating: "f", count: 32), windows: [window])
        let closed = RemoteApplication(name: "Closed", key: String(repeating: "e", count: 32), windows: [])
        let multiple = RemoteApplication(name: app.name, key: app.key, windows: [window, .init(title: "Second")])
        try check(closed.pickerAction == .confirmLaunch && app.pickerAction == .open(window)
                  && multiple.pickerAction == .chooseWindow, "Mac application row did not select the right scope")
        func lastRequest() throws -> RemoteApplicationRequest {
            guard let last = sent.last else { throw Failure(message: "No app request") }
            return try .read(last.payload)
        }
        func deliver(_ response: Response) throws {
            try check(viewer.receive(response.message(), reply: { _ in }), "Unrouted application response")
        }
        apps.refresh()
        let old = try lastRequest()
        apps.refresh()
        let current = try lastRequest()
        try deliver(.catalog([app], id: old.id))
        try check(apps.loading && apps.applications.isEmpty, "Stale list")
        let hidden = RemoteApplication.Window(title: "Minimized document", requiresRestore: true)
        let minimized = RemoteApplication(name: "Minimized", key: String(repeating: "b", count: 32), windows: [hidden])
        try deliver(.catalog([app, closed, minimized], id: current.id))
        try deliver(.thumbnail(Data([1, 2, 3]), windowID: window.id, id: current.id))
        try check(!apps.loading && apps.applications.count == 3 && apps.thumbnails.isEmpty, "Invalid preview")
        apps.toggleFavorite(app)
        apps.identifyHost(UUID())
        try check(apps.favorites.isEmpty, "Shared favorite between hosts")
        apps.identifyHost(hostID)
        try check(apps.favorites == [app.key], "Favorite not restored")
        apps.select(closed)
        apps.select(minimized)
        apps.select(minimized, window: hidden)
        apps.select(app, window: .init(title: "Same looking window"))
        try check(lastRequest() == current && !apps.switching, "Unauthorized selection")
        apps.select(app)
        let passive = try lastRequest()
        try check(passive.applicationID == app.id && passive.activate == false, "View-only selection requested focus")
        try deliver(.failure("Fixture", id: passive.id))
        launch = true
        apps.select(minimized, window: hidden)
        let restore = try lastRequest()
        try check(restore.windowID == hidden.id && restore.activate == true, "No explicit restoration activation")
        try deliver(.failure("Stale window", id: restore.id))
        apps.select(closed)
        let opening = try lastRequest()
        try check(apps.blocksInput && opening.applicationID == closed.id && opening.activate == true, "No activation gate")
        try deliver(.failure("Fixture", id: opening.id))
        try check(!apps.scoped && apps.failure == "Fixture", "Failure switched away from desktop")
        apps.select(app, window: window)
        let choice = try lastRequest()
        let selected = RemoteApplicationSelection(name: app.name, windowTitle: window.title, focused: true)
        try deliver(.state(selected, id: opening.id))
        try check(apps.switching && apps.selection == nil, "Stale switch")
        try deliver(.state(selected, id: choice.id))
        try check(apps.waitingForFrame && apps.blocksInput && apps.applications.isEmpty, "Input before presentation")
        apps.presented()
        try check(!apps.blocksInput && apps.selection == selected, "Selection not activated")
        try check(!apps.allowsInputSourceSwitch, "Legacy desktop host received a scoped input action")
        try deliver(.state(.init(epoch: selected.epoch, name: app.name, windowTitle: window.title, focused: false), id: nil))
        try check(apps.blocksInput && !apps.waitingForFrame, "Lost focus accepted input")
        apps.refresh()
        let duringResize = try lastRequest()
        try deliver(.catalog([app], id: duringResize.id))
        try deliver(.state(.init(name: app.name, windowTitle: window.title, focused: true), id: nil))
        try check(apps.blocksInput && apps.waitingForFrame, "Resize reused previous geometry")
        try check(apps.applications == [app], "Automatic resize invalidated the open picker")
        apps.presented()
        apps.desktop()
        try deliver(.state(nil, id: lastRequest().id))
        try check(apps.scoped && apps.blocksInput, "Desktop accepted stale frame")
        apps.presented()
        try deliver(.state(selected, id: nil))
        try check(!apps.scoped && !apps.blocksInput, "Unsolicited app selection")
        try check(transitions.filter { $0 == .presented }.count == 3, "Unexpected presentation count")
        apps.refresh()
        let revoked = try lastRequest()
        apps.permissionsChanged(mayView: false)
        try deliver(.catalog([app], id: revoked.id))
        try check(!apps.available && apps.applications.isEmpty && lastRequest().operation == .dismiss, "Stale grant")
        viewer.end()
        try check(apps.favorites.isEmpty && apps.confirmedSwitch == nil, "Connection data retained")
        print("PASS application picker, launch permission, refresh, stale replies, focus, resize, favorites and presentation gate")
    }

    @MainActor
    private static func checkPermissionSnapshotDispatch() throws {
        let host = AppleSessionExtensions()
        let viewer = AppleSessionExtensions()
        let consent = AppleSessionExtensions.Consent(hostAllows: true, viewerAllows: true)
        let gate = SessionPermissionGate(binding: .init(actorID: "fixture-viewer", targetID: "fixture-host"),
                                         permissions: [.view, .input])
        var mirror = SessionPermissionMirror()
        host.register(.sessionPermissions, requiring: .sessionPermissions, consent: { consent }) { _ in }
        viewer.register(.sessionPermissions, requiring: .sessionPermissions, consent: { consent }) { [weak viewer] message in
            guard let negotiated = viewer?.capabilities else { throw Failure(message: "Missing viewer agreement") }
            try mirror.receive(message, using: negotiated)
        }
        host.beginHost(advertised: true)
        guard let offer = viewer.beginViewer(hostAdvertised: true) else { throw Failure(message: "Missing offer") }
        var reply: Message?
        try check(host.receive(offer) { reply = $0 }, "Offer was not dispatched")
        guard let reply else { throw Failure(message: "Missing host agreement") }
        try check(viewer.receive(reply) { _ in }, "Reply was not dispatched")
        guard let negotiated = host.capabilities else { throw Failure(message: "Missing host agreement") }
        func publishPermissions() throws {
            guard let update = try gate.snapshot.message(using: negotiated) else { throw Failure(message: "Missing snapshot") }
            try check(viewer.receive(update) { _ in }, "Snapshot was not dispatched")
        }
        try publishPermissions()
        try check(mirror.snapshot?.permissions == [.view, .input], "Initial permissions did not reach the viewer")
        gate.replace(.view)
        try publishPermissions()
        try check(mirror.snapshot?.permissions == .view, "Viewer missed input withdrawal")
        viewer.end()
        try check(viewer.capabilities == nil, "Teardown retained the last agreement")
    }
}
