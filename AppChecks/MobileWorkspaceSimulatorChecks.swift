#if targetEnvironment(simulator)
import Foundation
import QuietDeskCore
import SwiftUI
import UIKit
@testable import QuietDeskMobile

@main
@MainActor
final class MobileWorkspaceChecks: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: "Checks", sessionRole: session.role)
        config.delegateClass = MobileWorkspaceScene.self
        return config
    }
}

@MainActor
private final class MobileWorkspaceScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    let results = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

    struct Failure: Error { let check: String }

    func require(_ value: Bool, _ name: String) throws {
        guard value else { throw Failure(check: name) }
    }

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene, Bundle.main.bundleIdentifier == "org.quietdesk.tests.mobileworkspace" else { return }
        let window = UIWindow(windowScene: scene)
        self.window = window
        Task { @MainActor in
            let status: String
            do {
                try await run(window)
                status = "PASS isolated SwiftUI workspace and session checks"
            } catch let issue as Failure {
                status = "FAIL " + issue.check
            } catch {
                status = "FAIL \(type(of: error))"
            }
            try? Data(status.utf8).write(to: results.appendingPathComponent("result.txt"), options: .atomic)
        }
    }

    private func run(_ window: UIWindow) async throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let store = MobileDeviceStore(directory: temporary, secrets: InMemoryMobileSecretStore())
        let relays = MobileRelayStore(directory: temporary, secrets: InMemoryMobileRelaySecretStore())
        let model = MobileHomeViewModel(store: store, relayStore: relays, discoverNearby: false)
        model.updater.autoCheckEnabled = false
        try require(MobileTab.allCases.map(\.id) == ["devices", "share", "mutual", "me"], "tab order")
        try require(!MobileConnectionMode.desktop.applicationOnly && !MobileConnectionMode.desktop.viewOnly, "default launch")
        var input = MobileViewerInputState()
        input.physicalFlags = 4
        input.draggingButton = 1
        let before = input.advance()
        input.release()
        try require(input.draggingButton == nil && input.physicalFlags == 0 && input.advance() == before + 1, "input release")
        for (index, name) in ["Studio Mac", "Linux NAS", "Windows 11", "Living room", "Lab"].enumerated() {
            try store.upsert(address: "192.0.2.\(index + 10)", port: 5908, name: name, code: "", deviceID: UUID())
        }
        model.reload()
        model.discoveredHosts = [
            .init(serviceName: "Near Mac", host: "192.0.2.15", port: 5908, deviceID: UUID())
        ]
        let example = try directory(model)
        try require(model.savedRecords.count == 5 && model.activeSession == nil, "unexpected connection")
        let dark = CommandLine.arguments.contains("--dark")
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        for tab in MobileTab.allCases {
            try await show(MobileRootView(viewModel: model, initialTab: tab), in: window, as: tab.id)
            if tab == .devices {
                model.searchText = "studio"
                try await capture(window, as: "search")
                let results = MobileDeviceCatalog(.all, query: model.searchText, snapshot: nil, book: model.account.addressBook,
                    saved: model.savedRecords, nearby: model.discoveredHosts, tcpOnly: store.isTCPOnly)
                try require(results.entries.count == 1 && model.searchText == "studio", "search")
                model.searchText = ""
            }
        }
        try await show(MobileDeviceActions(entry: example, addressBook: true) { _ in }, in: window, as: "actions")
        let hub = try community()
        try await consent(window, hub: hub)
        try await show(ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                MobileTrafficOverview(hub: hub, cached: false) {}
                MobileCommunityPreferences(hub: hub) { _, _ in }
            }.padding(18)
        }.background(MobilePalette.page), in: window, as: "balance")
        try await show(ScrollView {
            MobileOwnRelays(hub: hub, apply: { _, _ in }, manage: {}).padding(18)
        }.background(MobilePalette.page), in: window, as: "mine")
        try await show(ScrollView {
            VStack(spacing: 14) {
                MobileCommunityPlaza(hub: hub, canChange: true) { _, _ in }
            }.padding(18)
        }.background(MobilePalette.page), in: window, as: "plaza")
        try await relayTransfer(window, store: relays)
        try await gameKeys(window)
        try await video(window)
        try await switching(window)
        try await controls(window)
        try await preferences(window)
        try require(model.activeSession == nil, "render initiated a connection")
    }

    private func consent(_ window: UIWindow, hub: MobileRelayHub) async throws {
        let channel = MobileFileChannel(connection: 1, attempt: 2, authorization: 3, path: .mutual, login: nil, permission: nil)
        let bytes: UInt64 = 768 << 20
        let offer = ClipboardFileOffer(id: UUID(), names: ["SYNTHETIC-Report.zip"], count: 1, bytes: bytes)
        var review = MobileFileReview(channel: channel, action: .receive(offer))
        review.present(try MobileFileQuote(hub, path: channel.path, bytes: bytes))
        let first = review.decision
        try require(!review.advance(first) && review.second && review.decision != first && !review.checking,
                    "second decision did not have a separate identity")
        try require(!review.advance(first) && !review.checking, "duplicate decision accepted")
        try await show(MobileFileReviewContent(review: review, cancel: {}, approve: { _ in }), in: window, as: "transfer")
        let second = review.decision
        try require(review.advance(second) && !review.advance(second) && review.checking, "replayed transfer approval")
    }

    private func preferences(_ window: UIWindow) async throws {
        let name = "org.quietdesk.tests.preferences." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: name) else { throw Failure(check: "isolated preferences") }
        defer { defaults.removePersistentDomain(forName: name) }
        try require(MobileInputPreferences.read(defaults) == .init(trackpad: false, virtualMouse: true, pointerButtons: true),
                    "changed input defaults")
        let options = MobileInputPreferences(trackpad: true, virtualMouse: false, pointerButtons: true)
        options.store(defaults)
        var temporary = MobileInputPreferences.read(defaults)
        temporary.trackpad = false
        try require(temporary != options && MobileInputPreferences.read(defaults) == options, "session changed preferences")
        try await show(MobilePreferencesPage(defaults: defaults), in: window, as: "preferences")
    }

    private func controls(_ window: UIWindow) async throws {
        try require(MobileOperationGroup.allCases.map(\.rawValue) == ["快捷控制", "显示与声音", "输入与键鼠", "工具与系统"],
                    "session control groups")
        for width in [320, 375, 414, 744, 1024] {
            for height in [250, 320, 580, 800, 1200] {
                let stage = CGSize(width: width, height: height)
                let size = SessionPanelPresentation.size(in: stage, landscape: width > height)
                try require(size.width <= stage.width && size.width >= min(stage.width, 480) &&
                            size.height <= stage.height && size.height >= min(320, stage.height), "bottom sheet geometry")
            }
        }
        let session = MobileViewerSession(enableHardwareAudioOutput: false)
        session.target = .init(displayTitle: "SYNTHETIC", host: "192.0.2.8", port: 5908, key: nil)
        session.transition(to: .connected)
        session.hostName = "SYNTHETIC · Laptop"
        session.mediaPathLabel = "UDP 视频"
        session.roundTripMilliseconds = 19
        session.canControl = true
        session.hostSupportsLiveSettings = true
        session.supportsRemoteAudio = true
        session.supportsClipboardSync = true
        session.supportsDesktopActions = true
        session.supportsRestartSystem = true
        session.supportsLockScreenAction = true
        session.videoWidth = 1920
        session.videoHeight = 1080
        session.decodedFrameCount = 3
        session.hasDecodedVideo = true
        try require(!session.effectiveCanControl, "decode unlocked controls before presentation")
        session.presentedFirstPicture(connection: session.mailbox.activeConnectionToken)
        try require(session.effectiveCanControl, "missing control layout")
        var called = false
        let pressed = { called = true }
        func panel(landscape: Bool) -> some View {
            MobileOperationsPanel(session: session, showVirtualMouse: .constant(false), showPointerButtons: .constant(false),
                shortcutsVisible: .constant(true), zoomScale: .constant(1.2), onDisconnect: pressed, onRotate: pressed,
                onGameKeys: pressed, gameKeysActive: false, onKeyboard: pressed, onDismiss: pressed,
                onFullscreen: pressed, onCompact: pressed, onPassword: pressed, onApplications: pressed,
                onSystemAction: { _ in pressed() }, onMessage: { _ in pressed() }, onScreenshot: nil)
                .modifier(SessionPanelPresentation(landscape: landscape, closing: false, blocked: false, dismiss: pressed))
                .background(Color(red: 0.1, green: 0.15, blue: 0.24))
        }
        try await show(panel(landscape: false), in: window, as: "controls")
        func vertical(_ root: UIView) -> UIScrollView? {
            if let scroll = root as? UIScrollView, scroll.contentSize.height > scroll.bounds.height + 1 { return scroll }
            for subview in root.subviews {
                if let result = vertical(subview) { return result }
            }
            return nil
        }
        if let scroll = vertical(window) {
            let maxY = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
            scroll.setContentOffset(CGPoint(x: 0, y: maxY / 2), animated: false)
            try await capture(window, as: "controlinput")
            scroll.setContentOffset(CGPoint(x: 0, y: maxY), animated: false)
            try await capture(window, as: "controltools")
        } else if window.bounds.width < 500 {
            throw Failure(check: "operation cards not scrollable on phone")
        }
        session.viewOnly = true
        try await show(panel(landscape: true).frame(height: 318), in: window, as: "compact")
        try require(!called && !session.effectiveCanControl, "preview activated a remote command")
    }

    private func switching(_ window: UIWindow) async throws {
        let state = AccountStateSnapshot(rev: 1, phase: .loggedIn, server: .init(url: OfficialAccount.origin),
            account: .init(id: UUID(), username: "demo", displayName: "Synthetic"),
            device: .init(uuid: UUID(), name: "Test"), directoryEpoch: 1)
        guard let login = MobileHubScope(state) else { throw Failure(check: "missing switch owner") }
        let scope = MobileRelayMenu.Scope(attempt: 1, login: login, current: "rhome", peer: UUID(), nid: 123456789)
        let fixture = #"""
        [
          {"id":"rone","name":"SYNTHETIC · A","region":"East","exchange":true,"billing":"owned"},
          {"id":"rtwo","name":"SYNTHETIC · B","region":"West","exchange":true,"favorite":true,"preferredRegion":true,
           "billing":"mutual","available":"4831838208"},
          {"id":"rthree","name":"SYNTHETIC · C","exchange":true,"billing":"platform"},
          {"id":"rfour","name":"SYNTHETIC · D"}
        ]
        """#
        func menu(_ raw: String) throws -> MobileRelayMenu {
            let nodes = try JSONDecoder().decode([AccountIDConnection.RelayNode].self, from: Data(raw.utf8))
            return try MobileRelayMenu(scope: scope, nodes: nodes)
        }
        let items = try menu(fixture).choices
        try require(items.map(\.selection.path) == [.owned,.mutual,.platform,.platform] &&
                    items[1].detail.contains("4.5 GB"), "incorrect relay tariffs")
        for (key, value) in [("rtwo","rone"), ("rtwo","exchange/r"), ("West","x\\u202e"),
                             ("mutual","unknown"), ("4831838208","-1"), ("4831838208","42949672959999999999")] {
            try require((try? menu(fixture.replacingOccurrences(of: key, with: value))) == nil, "invalid relay menu")
        }
        try await show(ScrollView {
            MobileRelayChoices(choices: items) { _ in }.padding(16)
        }.background(Color.black).foregroundStyle(Color.white).environment(\.colorScheme, .dark),
                       in: window, as: "switch")
    }

    private func video(_ window: UIWindow) async throws {
        let viewer = MobileViewerSession(enableHardwareAudioOutput: false)
        let hello = Hello(name: "SYNTHETIC", width: 1920, height: 1080, settings: .automaticDefault, canControl: false,
            highRefreshVideoSettings: true, higherFrameRateVideoV1: true, hevcVideoV1: true, hevc444VideoV1: true,
            av1VideoV1: true, maximumVideoSettings: StreamSettings(longestEdge: 3840, framesPerSecond: 120, megabits: 30))
        viewer.hostSupportsLiveSettings = true
        viewer.videoWidth = hello.width
        viewer.videoHeight = hello.height
        viewer.appliedSettings = StreamSettings(longestEdge: 1920, framesPerSecond: 60, megabits: 15)
        viewer.videoOptions = MobileVideoOptions(hello, display: 120, hevc: true, av1: true, fullChroma: true)
        viewer.tuning = try VideoTuningSession(applied: .init(settings: viewer.appliedSettings, width: 1920, height: 1080))
        try await show(ScrollView {
            MobileSessionQualityPanel(session: viewer) { _ in }.padding(16)
        }.background(Color.black).foregroundStyle(Color.white).environment(\.colorScheme, .dark),
                       in: window, as: "video")
        try require(viewer.tuning?.pending == nil && viewer.codecPreference.selected == .automatic, "unexpected video change")
    }

    private func gameKeys(_ window: UIWindow) async throws {
        var draft = MobileGameKeyDraft(profile: .defaults)
        try require(draft.assign("LEFT") == 4 && draft.profile.labels == ["LEFT", "A", "S", "D", "W", "RIGHT"], "binding swap")
        draft.role = 5
        let before = draft.profile
        draft.assign("CTRL+X")
        try require(draft.profile == before, "binding rejected unknown key")
        for label in MobileGameKeyDraft.Category.allCases.flatMap(\.choices) + ["SPACE"] {
            draft.assign(label)
            try require(draft.profile.labels[5] == label && Set(draft.profile.codes).count == 6, "incomplete visual palette")
        }
        var wrote = false
        try await show(MobileGameKeyPicker(profile: draft.profile, enabled: false, canControl: true,
            save: { _ in wrote = true; return false }, toggle: { wrote = true }), in: window, as: "game")
        try require(!wrote, "binding preview changed input")
    }

    private func relayTransfer(_ window: UIWindow, store: MobileRelayStore) async throws {
        let key = try PairingKey.generate().code.replacingOccurrences(of: "-", with: "").lowercased()
        let raw = "quietdesk-relay:1|tls://lab.example:443|\(key)||off|U1lOVEhFVElD"
        guard let code = MobileRelayCode(raw), let empty = store.offlineRevision(code.endpoint) else {
            throw Failure(check: "parse offline code")
        }
        try require(code.name == "SYNTHETIC" && code.assist == .off && empty.node == nil, "relay fields")
        try require(MobileScannedCode.parse(raw) == nil && MobileScannedCode.parse(raw, accountOnly: true) == nil,
                    "relay code recognized as account or connection")
        for (pattern, invalid) in [(":1|",":2|"), ("tls:", "http:"), ("lab.", "a@lab."), ("lab.", "foo%40lab."),
                                   ("lab.", "a.."), (":443", ":0"), (":443", ":443/"), (":443", ":"),
                                   (key, "xx"), ("||", "|00|"), ("|off|","|maybe|"), ("U1lOVEhFVElD", "YQo"),
                                   ("U1lOVEhFVElD", "4oCu"), ("U1lOVEhFVElD", "ab"), ("U1lOVEhFVElD", "_w")] {
            try require(MobileRelayCode(raw.replacingOccurrences(of: pattern, with: invalid)) == nil, "invalid relay code")
        }
        try require(MobileRelayCode(raw.replacingOccurrences(of: "lab.example", with: "[2001:db8::4]")) != nil &&
                    MobileRelayCode(raw + String(repeating: "a", count: 513)) == nil &&
                    !MobileRelayCode.validName(String(repeating: "区", count: 41)), "relay bounds")
        try await show(MobileRelayImportSheet(code: code, revision: empty, store: store) {}.environment(\.scenePhase, .active), in: window, as: "import")
        try require(store.nodes().isEmpty, "scan wrote settings before confirmation")
        try code.save(in: store, reviewed: empty, certificate: nil)
        guard let first = store.offlineRevision(code.endpoint), let exported = MobileRelayCode.export(first, from: store),
              exported == raw, let qr = ConnectionQRCode.cgImage(forText: exported) else { throw Failure(check: "relay export") }
        guard let png = UIImage(cgImage: qr).pngData() else { throw Failure(check: "relay QR image") }
        let recognized = try MobilePhotoCodes.decode(png)
        try require(recognized == [raw], "offline QR system decode")
        try require(try MobilePhotoCodes.decode(Data()) == nil, "unreadable image accepted")
        try await show(MobileRelaySettingsSheet(relayStore: store) {}, in: window, as: "relay")
        try await show(MobileRelayExportSheet(revision: first, store: store).environment(\.isSceneCaptured, true),
                       in: window, as: "protected")
        try await show(MobileRelayNodeEditorSheet(relayStore: store, revision: first) {}, in: window, as: "manual")
        let replacement = try PairingKey.generate()
        try store.upsert(endpoint: code.endpoint, customName: code.name, accessKeyHex: replacement.code, peerAssist: .off)
        try require(MobileRelayCode.export(first, from: store) == nil &&
                    (try? code.save(in: store, reviewed: first, certificate: nil)) == nil &&
                    (try? store.remove(code.endpoint, reviewed: first)) == nil &&
                    store.loadAccessKeyData(for: code.endpoint) == replacement.data, "stale edit overwrote rotated key")
        try store.remove(code.endpoint)
    }

    private func community() throws -> MobileRelayHub {
        let fixture = #"""
        {
          "updated":1800000000,"available":"13421772800","held":"268435456","earned":"575668224","spent":"406847488",
          "platformDaily":"5368709120","platformRemaining":"3221225472","platformReported":true,
          "enabled":true,"consume":false,"canConsume":true,"canRegister":true,"canShare":true,
          "consumptionRevision":3,"qualityFirst":true,"priorityRevision":4,
          "preferences":{"region":"West","ownOnly":true,"threshold":"524288000","revision":5},
          "mine":[{"id":"rone","name":"SYNTHETIC · Home","region":"West","carrier":"Lab","registered":true,
            "canProbe":true,"checking":false,"checked":1800000000,"udp":true,"rttUs":15900,"load":114,
            "kbps":"20000","monthly":"107374182400","committed":"1073741824","concurrent":4,"startMinute":1380,
            "endMinute":480,"shared":false,"verified":true,"state":"private","revision":6}],
          "plaza":[{"id":"rtwo","nickname":"SYNTHETIC · 2","region":"East","carrier":"Lab","favorite":true,
            "udp":true,"rttUs":16500,"load":120,"uptime7":998,"uptime30":978},
            {"id":"rthree","nickname":"SYNTHETIC · 3","region":"West","carrier":"Lab","favorite":false,"udp":false}],
          "leaders":[{"alias":"146e234567","bytes":"2147483648"}]
        }
        """#
        func decode(_ text: String) throws -> MobileRelayHub { try JSONDecoder().decode(MobileRelayHub.self, from: Data(text.utf8)) }
        let hub = try decode(fixture)
        try require(hub.valid && hub.available.text == "12.5 GB" && hub.quota == "3 GB / 5 GB", "hub projection")
        try require((try? MobileFileQuote(hub, path: .platform, bytes: 16)) == nil, "own-only policy bypass")
        let open = fixture.replacingOccurrences(of: #""ownOnly":true"#, with: #""ownOnly":false"#)
        let disabled = try decode(open)
        try require((try? MobileFileQuote(disabled, path: .mutual, bytes: 16)) == nil, "disabled consumption")
        let charging = try decode(open.replacingOccurrences(of: #""consume":false"#, with: #""consume":true"#))
        for path in [SessionLinkSummary.Path.mutual, .platform] {
            let limit: UInt64 = 500 << 20
            let exact = try MobileFileQuote(charging, path: path, bytes: limit)
            let above = try MobileFileQuote(charging, path: path, bytes: limit + 1)
            try require(!exact.requiresSecond && above.requiresSecond && !exact.samePolicy(as: above) &&
                        (try? MobileFileQuote(charging, path: path, bytes: .max)) == nil, "threshold or overflow")
        }
        let duplicate = try decode(fixture.replacingOccurrences(of: "rthree", with: "rtwo"))
        try require(!duplicate.valid && hub.filtered(region: "West", favorites: true).isEmpty, "invalid hub node")
        let precise = try decode(fixture.replacingOccurrences(of: "13421772800", with: "9007199254740993"))
        try require(precise.available.bytes == 9007199254740993, "hub balance precision")
        let unknown = try decode(fixture.replacingOccurrences(of: #""platformReported":true"#, with: #""platformReported":false"#))
        try require(unknown.quota == QuietDeskText.text("暂未上报"), "unreported quota")
        try require(MobileTrafficAmount.threshold("0,5", unit: .gb)?.bytes == 536870912 &&
                    MobileTrafficAmount.threshold("500", unit: .mb)?.bytes == 524288000 &&
                    MobileTrafficAmount.threshold("1024", unit: .gb)?.bytes == 1099511627776, "unit conversion")
        for value in ["0","-1","1024.000001","100e3","12.1234567"] {
            try require(MobileTrafficAmount.threshold(value, unit: .gb) == nil, "invalid threshold")
        }
        let state = AccountStateSnapshot(rev: 1, phase: .loggedIn, server: .init(url: OfficialAccount.origin),
            account: .init(id: UUID(), username: "demo", displayName: "Synthetic"),
            device: .init(uuid: UUID(), name: "Test"), directoryEpoch: 1)
        guard let owner = MobileHubScope(state) else { throw Failure(check: "missing hub owner") }
        let unsafe: [MobileHubCommand.Change] = [.consume(true), .share("rone", true), .limit(ownOnly: false, threshold: 1),
                                                  .region("X"), .favorite("missing", true), .quality(true), .probe("rtwo")]
        for input in unsafe {
            let order = try? MobileHubCommand.change(input, in: hub, scope: owner)
            try require(order == nil, "unreviewed or unavailable hub operation")
        }
        let publish = try MobileHubCommand.change(.share("rone", true), in: hub, scope: owner, confirmed: true)
        let probe = try MobileHubCommand.change(.probe("rone"), in: hub, scope: owner)
        let owned = hub.mine[0]
        try require(publish.node == owned.id && publish.revision == owned.revision && publish.consent == true
                    && probe.node == owned.id && probe.consent == nil, "publication and probe scopes")
        try require(owned.limits.contains("23:00–08:00 UTC") && owned.limits.contains("20 Mbps") &&
                    owned.limits.contains("1 GB / 100 GB"), "overnight limits")
        let blocked = try decode(fixture.replacingOccurrences(of: "private", with: "blocked"))
        try require((try? MobileHubCommand.change(.share("rone", true), in: blocked, scope: owner, confirmed: true)) == nil,
                    "blocked relay publication")
        let consent = try MobileHubCommand.change(.consume(true), in: hub, scope: owner, confirmed: true)
        let saved = try MobileHubCommand.change(.favorite("rthree", true), in: hub, scope: owner)
        try require(saved.node == "rthree" && saved.revision == 5 && saved.consent == nil &&
                    hub.filtered(region: "", favorites: true).map(\.id) == ["rtwo"] &&
                    hub.filtered(region: "West", favorites: false).map(\.id) == ["rthree"] &&
                    MobileTrafficAmount.percent(hub.plaza[1].load) == "—", "regional filter or favorite selection")
        let region = try MobileHubCommand.change(.region("East"), in: hub, scope: owner)
        try require(consent.revision == 3 && consent.consent == true && region.revision == 5 && region.consent == nil, "command rev")
        let base = OfficialAccount.origin
        let token = String(repeating: "x", count: 43)
        try require(owner.webDestination(base + "/link/" + token + "#nodes", base: base, section: .nodes) != nil &&
                    owner.webDestination(base + "/link/" + token + "#billing", base: base, section: .nodes) == nil &&
                    owner.webDestination(base + ".wrong/link/" + token + "#nodes", base: base + ".wrong", section: .nodes) == nil &&
                    owner.webDestination(base + ".wrong/link/" + token + "#nodes", base: base, section: .nodes) == nil, "untrusted link")
        return charging
    }

    private func directory(_ model: MobileHomeViewModel) throws -> MobileDeviceEntry {
        guard let saved = model.savedRecords.first, let id = saved.deviceID else { throw Failure(check: "saved record") }
        let visible = AccountPeerState(uuid: UUID(), nid: 321654987, name: "SYNTHETIC · Studio", platform: "macos",
                                       online: true, status: .connectable, nativeDeviceID: id)
        let offline = AccountPeerState(uuid: UUID(), nid: 234567891, name: "Windows", platform: "windows",
                                       online: false, status: .offline)
        let alias = AccountPeerState(uuid: UUID(), nid: 432165987, name: "Second agent", platform: "windows",
                                     online: true, status: .connectable, representedBy: offline.uuid)
        let state = AccountStateSnapshot(rev: 2, phase: .loggedIn, device: .init(uuid: UUID(), name: "iOS"),
            devices: [visible, offline, alias], directoryEpoch: 1)
        let same = DiscoveredLANHost(serviceName: "Same Mac", host: "192.0.2.111", port: 5908, deviceID: id)
        let different = DiscoveredLANHost(serviceName: "Reused IP", host: saved.address, port: saved.port, deviceID: UUID())
        func list(_ filter: MobileDeviceFilter, search: String = "") -> [MobileDeviceEntry] {
            MobileDeviceCatalog(filter, query: search, snapshot: state, book: model.account.addressBook, saved: [saved],
                                nearby: [same, same, different], tcpOnly: model.store.isTCPOnly).entries
        }
        try require(MobileDeviceFilter.allCases == [.all, .account, .saved, .nearby], "filter order")
        let all = list(.all)
        try require(all.count == 3 && all[0].record == saved && all[0].route?.device == visible.uuid, "matched device was duplicated")
        try require(all[2].record == nil && all[2].nearby == different, "reused endpoint inherited credentials")
        try require(list(.account).count == 2 && list(.saved).count == 1 && list(.nearby).count == 2, "source filter")
        try require(list(.all, search: "321-654-987").first?.route?.device == visible.uuid, "numeric search")
        try require(list(.nearby)[0].record == saved && list(.saved)[0].nearby == same, "DHCP match")
        try require(all[0].enabled(.applications) && !all[0].enabled(.wake) &&
                    !all[1].enabled(.desktop) && !all[1].enabled(.files) && !all[1].enabled(.applications),
                    "action availability")
        try require(all[0].actions(addressBook: true) == [.details, .files, .view, .applications, .wake,
                                                          .profile, .edit, .delete, .remove], "action order")
        try require(all[2].actions(addressBook: false).last == .save &&
                    all[2].actions(addressBook: false).allSatisfy { !$0.destructive }, "unpaired actions")
        return all[0]
    }

    func show<Content: View>(_ content: Content, in window: UIWindow, as name: String) async throws {
        let root = VStack(spacing: 0) {
            Text(verbatim: "SYNTHETIC PREVIEW")
                .font(.caption2.weight(.bold)).foregroundStyle(.white).padding(.vertical, 3)
                .frame(maxWidth: .infinity).background(Color.indigo)
            content
        }
        window.rootViewController = UIHostingController(rootView: root)
        window.makeKeyAndVisible()
        try await capture(window, as: name)
    }

    func capture(_ window: UIWindow, as name: String) async throws {
        try await Task.sleep(for: .milliseconds(460))
        window.layoutIfNeeded()
        try require(window.bounds.width > 0 && window.rootViewController?.view.window === window, "window")
        let format = UIGraphicsImageRendererFormat()
        format.scale = window.bounds.width > 500 ? 1.0 : 1.4
        var drawn = false
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            drawn = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        guard drawn, let png = image.pngData(), png.count > 3000 else { throw Failure(check: name) }
        try png.write(to: results.appendingPathComponent(name + ".png"), options: .atomic)
    }
}
#endif
