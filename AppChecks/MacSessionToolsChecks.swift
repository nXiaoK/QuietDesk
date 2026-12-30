import CoreVideo
import Foundation
import QuietDeskCore

@main
struct MacSessionToolsChecks {
    struct Failure: Error { let detail: String }

    @MainActor
    static func main() async throws {
        let hostExtensions = AppleSessionExtensions()
        let viewerExtensions = AppleSessionExtensions()
        let binding = SessionPermissionBinding(actorID: "fixture-viewer", targetID: "fixture-host")
        var reads = 0
        let summary = SessionSystemSummary(osVersion: "Fixture OS", memoryMiB: 8192)
        let host = MacHostSessionTools(binding: binding) { reads += 1; return summary }
        let viewer = ViewerSessionTools()
        var toHost: [Message] = []
        var toViewer: [Message] = []
        host.register(in: hostExtensions) { toViewer.append($0) }
        viewer.register(in: viewerExtensions, send: { toHost.append($0) }, permissionsChanged: { _ in })
        host.setPermissions([.view, .chat, .systemSummary], screenshotEligible: true)
        hostExtensions.beginHost(advertised: true)
        guard let offer = viewerExtensions.beginViewer(hostAdvertised: true) else {
            throw Failure(detail: "Missing viewer capability offer")
        }
        func deliverToViewer() throws {
            while !toViewer.isEmpty { _ = try viewerExtensions.receive(toViewer.removeFirst(), reply: { _ in }) }
        }
        func deliverToHost() throws {
            while !toHost.isEmpty { _ = try hostExtensions.receive(toHost.removeFirst(), reply: { _ in }) }
        }

        _ = try hostExtensions.receive(offer, reply: { toViewer.append($0) })
        try host.negotiated()
        try deliverToViewer()
        try check(viewer.snapshot?.sessionID == binding.sessionID && reads == 0, "Snapshot binding or eager summary")
        try check(!viewer.allows(.screenshot), "Screenshot starts denied")
        host.setScreenshotAllowed(true)
        try deliverToViewer()
        try check(viewer.allows([.view, .screenshot]), "Explicit screenshot grant missing")
        let other = MacHostSessionTools(binding: .init(actorID: "other-viewer", targetID: "fixture-host"))
        other.setPermissions([.view], screenshotEligible: true)
        try check(!other.gate.snapshot.permissions.contains(.screenshot), "Screenshot grant leaked to a second session")
        host.setPermissions([.view, .chat, .systemSummary], screenshotEligible: false)
        try deliverToViewer()
        try check(!viewer.allows(.screenshot), "Policy change left screenshot authorized")
        try await checkPreparedScreenshots()
        try viewer.setChatConsent(true)
        try deliverToHost()
        do {
            try host.sendChat("one-sided")
            throw Failure(detail: "One-sided consent allowed chat")
        } catch is DeskError {}
        try host.setChatConsent(true)
        try deliverToViewer()
        try viewer.sendChat("viewer message")
        try host.sendChat("host message")
        try deliverToViewer()
        try deliverToHost()
        try check(viewer.transcript.last?.text == "host message" && host.transcript.last?.text == "viewer message",
                  "Native Apple models did not deliver chat in both directions")
        try viewer.requestSummary()
        try deliverToHost()
        try deliverToViewer()
        try check(viewer.summary == .available(summary) && reads == 1, "Explicit summary request failed")
        host.setPermissions([.view])
        try deliverToViewer()
        try deliverToHost()
        try check(viewer.transcript.isEmpty && host.transcript.isEmpty && viewer.summary == nil,
                  "Revoked tools retained session content")
        viewerExtensions.end()
        hostExtensions.end()
        try check(viewer.snapshot == nil && host.gate.snapshot.permissions.isEmpty, "Teardown retained authorization")

        let legacyExtensions = AppleSessionExtensions()
        let legacyHost = MacHostSessionTools(binding: binding)
        var legacyMessages: [Message] = []
        legacyHost.register(in: legacyExtensions) { legacyMessages.append($0) }
        legacyHost.setPermissions([.view, .chat])
        legacyExtensions.beginHost(advertised: true)
        try check(legacyMessages.isEmpty && !legacyHost.hasChat, "Old viewer received unsolicited tools")
        legacyExtensions.end()
        print("Mac host and shared Apple viewer tools: legacy, session binding, bilateral chat, requested summary, withdrawal and teardown")
    }

    @MainActor
    private static func checkPreparedScreenshots() async throws {
        func frame() throws -> CVPixelBuffer {
            var image: CVPixelBuffer?
            let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
            guard CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, attributes, &image) == kCVReturnSuccess,
                  let image else { throw Failure(detail: "Could not create synthetic frame") }
            CVPixelBufferLockBaseAddress(image, [])
            if let bytes = CVPixelBufferGetBaseAddress(image) { memset(bytes, 255, CVPixelBufferGetDataSize(image)) }
            CVPixelBufferUnlockBaseAddress(image, [])
            return image
        }
        let displayed = try frame()
        let enqueued = try frame()
        let unrelated = try frame()
        var candidates = PresentedScreenshotFrames()
        candidates.append(displayed, at: 10)
        candidates.append(enqueued, at: 12)
        try check(candidates.confirmed(nil, now: 12) == nil, "No displayed surface")
        try check(candidates.confirmed(displayed, now: 12) === displayed, "Captured enqueued frame instead of presented frame")
        try check(candidates.confirmed(displayed, now: 13) == nil, "New submission revived stale displayed frame")
        try check(candidates.confirmed(unrelated, now: 12) == nil, "Accepted another renderer's surface")
        candidates.removeAll()
        try check(candidates.confirmed(enqueued, now: 12) == nil, "Stream reset retained a screenshot candidate")
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: path) }
        guard let png = RemoteFrameSnapshot(frame: displayed).pngData() else { throw Failure(detail: "Synthetic PNG encoding") }
        let output = path.appendingPathComponent("sample.png")
        try png.write(to: output, options: .atomic)
        let stored = try Data(contentsOf: output)
        try check(stored == png, "Atomic PNG round trip")
        do {
            try png.write(to: output.appendingPathComponent("invalid.png"), options: .atomic)
            throw Failure(detail: "Invalid destination reported as a successful write")
        } catch is CocoaError {}
        var authorizationChecks = 0
        do {
            try await Task.detached {
                try RemoteFrameSnapshot.writePNG(Data([1]), to: output) {
                    authorizationChecks += 1
                    return authorizationChecks == 1
                }
            }.value
            throw Failure(detail: "Screenshot published after authorization was revoked")
        } catch let error as CocoaError where error.code == .userCancelled {}
        let afterRevocation = try Data(contentsOf: output)
        try check(afterRevocation == png && authorizationChecks == 2, "Final authorization did not protect destination")
        let files = try FileManager.default.contentsOfDirectory(atPath: path.path)
        try check(files == ["sample.png"], "Revoked screenshot left a staged file")
        try await Task.detached {
            try RemoteFrameSnapshot.writePNG(Data([2]), to: output) { true }
        }.value
        let afterSave = try Data(contentsOf: output)
        try check(afterSave == Data([2]), "Authorized screenshot did not replace destination")
        print("Screenshot consent, policy withdrawal, session isolation, exact and stale frame selection, PNG storage and failure")
    }

    static func check(_ condition: Bool, _ detail: String) throws {
        guard condition else { throw Failure(detail: detail) }
    }
}
