import Foundation
import QuietDeskCore

func runRemoteApplicationChecks() {
    typealias Request = RemoteApplicationRequest
    typealias Response = RemoteApplicationResponse
    let key = String(repeating: "a", count: 32)
    let window = RemoteApplication.Window(title: "项目文件")
    let app = RemoteApplication(name: "示例", key: key, windows: [window])
    let id = UUID()

    run("Remote application respects capability negotiation and leaves old input unchanged") {
        var old = SessionCapabilities.host(local: [.sessionPermissions])
        var viewer = SessionCapabilities.viewer(hostAdvertised: true, local: [.sessionPermissions, .remoteApplication])
        try viewer.receive(old.receive(viewer.initialOffer()!.payload)!.payload)
        try check(!viewer.negotiated.contains(.remoteApplication), "Old host negotiated app access")
        var input = RemoteInput(kind: .down)
        let original = try JSONEncoder().encode(input)
        try check(!String(decoding: original, as: UTF8.self).contains("applicationEpoch"), "Changed legacy payload")
        input.applicationEpoch = id
        try check(Wire.readJSON(RemoteInput.self, JSONEncoder().encode(input)).applicationEpoch == id, "Lost epoch")
    }

    run("Remote application only requires explicit consent and never negotiates a desktop fallback") {
        let picker = Hello.applicationPicker(name: "Test", settings: StreamSettings(), canControl: true, deviceID: nil)
        let hello = try Wire.readJSON(Hello.self, picker.announceCapabilities().message.payload)
        try hello.validateApplicationMode(requested: true)
        try check(hello.providesDisplayState && hello.displays == nil && hello.displaySwitchingV1 == nil, "Exposed display list")
        try check(hello.inputActions == nil && hello.supportsInputActions && hello.supportsApplicationInputActions,
                  "Scoped actions must not advertise legacy desktop input")
        var legacy = hello
        legacy.applicationInputActionsV1 = nil
        try legacy.validate()
        try check(!legacy.supportsInputActions && !legacy.supportsApplicationInputActions, "Enabled actions on an old picker")
        let ordinary = Hello(name: "Test", width: 800, height: 600, settings: StreamSettings(), canControl: false)
        try ordinary.validateApplicationMode(requested: false)
        try rejects("Accepted a normal hello for a restricted connection") { try ordinary.validateApplicationMode(requested: true) }
        var invalid = ordinary
        invalid.applicationOnlyV1 = true
        try rejects("Accepted conflicting features") { try invalid.validate() }
        for version in [false, true] {
            var host = SessionCapabilities.host(local: [.applicationOnly, .sessionPermissions, .remoteApplication])
            var viewer = SessionCapabilities.viewer(hostAdvertised: true,
                local: version ? [.applicationOnly, .sessionPermissions, .remoteApplication] : [.sessionPermissions, .remoteApplication])
            try viewer.receive(host.receive(viewer.initialOffer()!.payload)!.payload)
            try check(host.supportsApplicationOnly == version && viewer.supportsApplicationOnly == version,
                      "An ordinary picker cannot acknowledge application-only mode")
        }
    }

    run("Remote application restoration is optional and never applied to a visible group") {
        let minimized = RemoteApplication.Window(title: "缩小", requiresRestore: true)
        let mixed = RemoteApplication(name: "示例", key: key, windows: [window, minimized])
        let hidden = RemoteApplication(name: "隐藏", key: key, windows: [minimized])
        try check(!mixed.requiresRestore(nil) && mixed.requiresRestore(minimized) && hidden.requiresRestore(nil),
                    "Restoring a mixed group would change an unselected window")
        let legacy = try Response.catalog([app], id: id).message()
        try check(!String(decoding: legacy.payload, as: UTF8.self).contains("requiresRestore"), "Default window changed on wire")
        let restored = try Response.catalog([mixed], id: id).message()
        try check(Response.read(restored.payload).applications == [mixed], "Missing restoration indication")
    }

    run("Remote application round-trips catalog, scoped selection and desktop return") {
        for request in [Request(.list), Request(.dismiss, id: id), Request(.select, applicationID: app.id),
                        Request(.select, applicationID: app.id, windowID: window.id, activate: false),
                        Request(.select, applicationID: app.id, activate: true), Request(.desktop)] {
            let message = try request.message()
            try check(message.kind == .remoteApplication && Request.read(message.payload) == request, "Request mismatch")
            try rejects("Accepted request as host response") { _ = try Response.read(message.payload) }
        }
        let selection = RemoteApplicationSelection(name: app.name, windowTitle: window.title, focused: true)
        for response in [Response.catalog([app], id: id), .thumbnail(Data(count: 5500), windowID: window.id, id: id),
                         .state(selection, id: id), .state(selection, id: nil), .state(nil, id: id), .failure("请刷新", id: id)] {
            let message = try response.message()
            try check(message.kind == .remoteApplication && Response.read(message.payload) == response, "Response mismatch")
            try rejects("Accepted response as viewer request") { _ = try Request.read(message.payload) }
        }
    }

    run("Remote application rejects invalid references, ambiguous state and oversized content") {
        try rejects("Unexpected activation") { _ = try Request(.list, activate: true).message() }
        try rejects("Missing app") { _ = try Request(.select, windowID: window.id).message() }
        try rejects("Mixed modes") { _ = try Request(.desktop, applicationID: id).message() }
        try rejects("Unsolicited return") { _ = try Response.state(nil, id: nil).message() }
        try rejects("Repeated app") { _ = try Response.catalog([app, app], id: id).message() }
        let other = RemoteApplication(name: "Duplicate", key: key, windows: [window])
        try rejects("Repeated window") { _ = try Response.catalog([app, other], id: id).message() }
        try rejects("Control character") { _ = try Response.failure("bad\nname", id: id).message() }
        try rejects("Oversized label") { _ = try Response.failure(String(repeating: "字", count: 86), id: id).message() }
        try rejects("Oversized thumbnail") {
            _ = try Response.thumbnail(Data(count: Response.maximumThumbnailBytes + 1), windowID: id, id: id).message()
        }
        try rejects("Oversized envelope") { _ = try Response.read(Data(count: Response.maximumBytes + 1)) }
        let payload = Data("{\"operation\":\"state\",\"id\":\"\(id)\",\"applications\":[]}".utf8)
        try rejects("Mixed response") { _ = try Response.read(payload) }
    }
}
