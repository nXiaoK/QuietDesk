import AppKit
import PDFKit
import QuietDeskCore

@MainActor
private final class FakePrintPanel: SessionPDFPrintPanel {
    var completion: ((SessionPDFPrintOutcome) -> Void)?
    var presentations = 0
    var canPresent = true
    var document: PDFDocument?

    func show(document: PDFDocument, title: String, completion: @escaping (SessionPDFPrintOutcome) -> Void) {
        precondition(document.pageCount == 1 && ["sample.pdf", "Print Job.pdf"].contains(title))
        presentations += 1
        self.document = document
        self.completion = completion
    }

    func cancel() { completion = nil; document = nil }
}

@main
struct MacSessionPDFPrintChecks {
    @MainActor
    static func main() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("PrintChecks-\(UUID())")
        let sender = root.appendingPathComponent("sender")
        let receiver = root.appendingPathComponent("receiver")
        try files.createDirectory(at: sender, withIntermediateDirectories: true)
        try files.createDirectory(at: receiver, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        let pdf = sender.appendingPathComponent("sample.pdf")
        let fakePanel = FakePrintPanel()
        var bounds = CGRect(x: 0, y: 0, width: 240, height: 160)
        let context = CGContext(pdf as CFURL, mediaBox: &bounds, nil)!
        context.beginPDFPage(nil)
        context.fill(CGRect(x: 20, y: 20, width: 20, height: 20))
        context.endPDFPage()
        context.closePDF()

        let host = MacSessionPDFPrint(host: true, temporaryDirectory: sender, consoleUnlocked: { true })
        let viewer = MacSessionPDFPrint(host: false, temporaryDirectory: receiver, makePanel: { fakePanel })
        let hostExtensions = AppleSessionExtensions()
        let viewerExtensions = AppleSessionExtensions()
        var permission = true
        var localHostAction = false
        var localViewerAction = false
        var lastPrintOffer: Message?
        var tamperFileName = false
        let wireFixture = ProcessInfo.processInfo.environment["QUIETDESK_WINDOWS_PDF_FIXTURE"].map { URL(fileURLWithPath: $0) }
        var captureWire = false
        var printWire = Data()
        hostExtensions.registerOutbound(.sessionPermissions)
        viewerExtensions.registerOutbound(.sessionPermissions)
        host.register(in: hostExtensions, allowed: { permission }, localConfirmation: { localHostAction }) { message in
            var message = message
            if message.kind == .pdfPrintControl { lastPrintOffer = message }
            if tamperFileName, message.kind == .pdfPrintFile, message.payload[16] == MessageKind.clipboardEntry.rawValue {
                var entry = try! JSONSerialization.jsonObject(with: message.payload.dropFirst(17)) as! [String: Any]
                entry["path"] = "../escape.pdf"
                var payload = Data(message.payload.prefix(17))
                payload.append(try! JSONSerialization.data(withJSONObject: entry))
                message = Message(.pdfPrintFile, payload)
            }
            if captureWire { printWire.append(try! message.framed()) }
            _ = try! viewerExtensions.receive(message, reply: { _ in })
        }
        viewer.register(in: viewerExtensions, allowed: { permission }, localConfirmation: { localViewerAction }) {
            _ = try! hostExtensions.receive($0, reply: { _ in })
        }
        hostExtensions.beginHost(advertised: true)
        precondition(!host.available && !viewer.available)
        let offer = viewerExtensions.beginViewer(hostAdvertised: true)!
        _ = try hostExtensions.receive(offer) {
            _ = try! viewerExtensions.receive($0, reply: { _ in })
        }
        precondition(host.available && viewer.available)
        func wait(line: UInt = #line, _ predicate: () -> Bool) async throws {
            for _ in 0..<300 {
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            fatalError("PDF workflow did not reach expected state", line: line)
        }

        host.sendPDF(pdf)
        try await wait { viewer.offer != nil }
        precondition(try! files.contentsOfDirectory(atPath: receiver.path).isEmpty)
        viewer.cancel()
        precondition(!host.active && !viewer.active)
        host.sendPDF(pdf)
        try await wait { viewer.offer != nil }
        host.cancel()
        precondition(!host.active && !viewer.active)
        host.sendPDF(pdf)
        try await wait { viewer.offer != nil }
        let firstOffer = viewer.offer!.id
        host.sendPDF(pdf)
        precondition(viewer.offer?.id == firstOffer)
        viewer.accept()
        try await wait { viewer.readyName != nil && host.status?.contains("已传输") == true }
        precondition(fakePanel.presentations == 0)
        fakePanel.canPresent = false
        viewer.openPanel()
        precondition(viewer.readyName != nil && fakePanel.presentations == 0)
        fakePanel.canPresent = true
        viewer.openPanel()
        precondition(fakePanel.presentations == 1)
        fakePanel.completion?(.submitted)
        precondition(host.status?.contains("作业提交到打印队列") == true && !viewer.active)
        try await wait { (try? files.contentsOfDirectory(atPath: receiver.path).isEmpty) == true }

        host.sendPDF(pdf)
        try await wait { viewer.offer != nil }
        viewer.accept()
        try await wait { viewer.readyName != nil }
        viewer.openPanel()
        permission = false
        host.accessChanged()
        viewer.accessChanged()
        precondition(!host.active && !viewer.active && fakePanel.completion == nil)
        try await wait { (try? files.contentsOfDirectory(atPath: receiver.path).isEmpty) == true }

        permission = true
        let corrupt = sender.appendingPathComponent("corrupt.pdf")
        try Data("bad file".utf8).write(to: corrupt)
        host.sendPDF(corrupt)
        try await wait { viewer.offer != nil }
        viewer.accept()
        try await wait { !host.active && !viewer.active }
        precondition(viewer.status?.contains("无法打开") == true && fakePanel.presentations == 2)
        try await wait { (try? files.contentsOfDirectory(atPath: receiver.path).isEmpty) == true }

        tamperFileName = true
        host.sendPDF(pdf)
        try await wait { viewer.offer != nil }
        viewer.accept()
        try await wait { !host.active && !viewer.active }
        precondition(fakePanel.presentations == 2)
        precondition(!files.fileExists(atPath: root.appendingPathComponent("escape.pdf").path))
        try await wait { (try? files.contentsOfDirectory(atPath: receiver.path).isEmpty) == true }

        tamperFileName = false
        let printTest = root.appendingPathComponent("synthetic-print.test")
        try """
            {
              OPERATION Print-Job
              GROUP operation-attributes-tag
              ATTR charset attributes-charset utf-8
              ATTR language attributes-natural-language en
              ATTR uri printer-uri $uri
              ATTR name job-name "Synthetic landscape shape"
              ATTR mimeMediaType document-format application/pdf
              GROUP job-attributes-tag
              ATTR keyword media iso_a4_210x297mm
              ATTR keyword sides two-sided-long-edge
              FILE $filename
              STATUS successful-ok
              EXPECT job-id
            }
            """.write(to: printTest, atomically: true, encoding: .utf8)
        host.startQueue()
        precondition(!host.queueActive)
        localHostAction = true
        host.startQueue()
        try await wait { host.queueURI != nil }
        let sourceURI = host.queueURI!
        let discovered = await listsDestination(host.queueName!)
        precondition(discovered)
        let sourceAccepted = await submit(pdf, to: sourceURI, using: printTest)
        precondition(sourceAccepted)
        try await wait { host.queuedJob != nil }
        precondition(host.queuedJob?.media == "iso_a4_210x297mm")
        precondition(host.queuedJob?.sides == "two-sided-long-edge")
        let duplicateAccepted = await submit(pdf, to: sourceURI, using: printTest)
        precondition(!duplicateAccepted)
        precondition(viewer.offer == nil)
        localHostAction = false
        host.sendQueuedPDF()
        precondition(host.queuedJob != nil)
        localHostAction = true
        captureWire = wireFixture != nil
        host.sendQueuedPDF()
        try await wait { viewer.offer != nil }
        let queueOffer = lastPrintOffer!
        viewer.accept()
        precondition(viewer.offer != nil)
        localViewerAction = true
        viewer.accept()
        try await wait { viewer.readyName != nil }
        captureWire = false
        if let wireFixture {
            try printWire.write(to: wireFixture, options: .atomic)
            try Data(contentsOf: pdf).write(to: wireFixture.deletingLastPathComponent().appendingPathComponent("sample.pdf"), options: .atomic)
        }
        localViewerAction = false
        viewer.openPanel()
        precondition(viewer.readyName != nil)
        localViewerAction = true
        viewer.openPanel()

        let outputQueue = try MacPrintIngress(root: root)
        defer { outputQueue.stop() }
        var outputReady = false
        var outputJob: MacPrintIngress.Job?
        outputQueue.watch(allowed: { true }, ready: { outputReady = true }) { outputJob = try? $0.get() }
        try await wait { outputReady }
        let received = root.appendingPathComponent("received.pdf")
        precondition(fakePanel.document?.write(to: received) == true)
        let outputAccepted = await submit(received, to: outputQueue.uri, using: printTest)
        precondition(outputAccepted)
        try await wait { outputJob != nil }
        precondition(outputJob?.pdf.page(at: 0)?.bounds(for: .mediaBox) == bounds)
        fakePanel.completion?(.submitted)
        precondition(host.status?.contains("出纸状态未知") == true)
        _ = try viewerExtensions.receive(queueOffer, reply: { _ in })
        precondition(!viewer.active)
        try await wait {
            Set((try? files.contentsOfDirectory(atPath: sender.path)) ?? []) == ["sample.pdf", "corrupt.pdf"]
        }
        try await wait { (try? files.contentsOfDirectory(atPath: receiver.path).isEmpty) == true }
        print("Two loopback IPP queues, local approvals, PDF media/duplex metadata, replay refusal and spool cleanup passed")

        host.sendPDF(pdf)
        try await wait { viewer.offer != nil }
        viewer.accept()
        try await wait { viewer.readyName != nil }
        viewer.openPanel()
        viewer.cancel()
        precondition(!host.active && !viewer.active && fakePanel.completion == nil)
        try await wait { (try? files.contentsOfDirectory(atPath: receiver.path).isEmpty) == true }
        precondition(files.fileExists(atPath: pdf.path))

        host.startQueue()
        try await wait { host.queueURI != nil }
        let cancelledURI = host.queueURI!
        host.cancel()
        precondition(!host.queueActive)
        try await wait {
            Set((try? files.contentsOfDirectory(atPath: sender.path)) ?? []) == ["sample.pdf", "corrupt.pdf"]
        }
        let cancelledAccepted = await submit(pdf, to: cancelledURI, using: printTest)
        precondition(!cancelledAccepted && viewer.offer == nil)

        host.startQueue()
        try await wait { host.queueURI != nil }
        let secondAccepted = await submit(pdf, to: host.queueURI!, using: printTest)
        precondition(secondAccepted)
        try await wait { host.queuedJob != nil }
        host.sendQueuedPDF()
        try await wait { viewer.offer != nil }
        viewer.accept()
        try await wait { viewer.readyName != nil && host.status?.contains("已传输") == true }
        viewer.openPanel()
        viewerExtensions.end()
        hostExtensions.end()
        precondition(host.status?.contains("打印结果未确认") == true && fakePanel.completion == nil)
        try await wait {
            Set((try? files.contentsOfDirectory(atPath: sender.path)) ?? []) == ["sample.pdf", "corrupt.pdf"]
                && (try? files.contentsOfDirectory(atPath: receiver.path).isEmpty) == true
        }
        let legacyHost = MacSessionPDFPrint(host: true, temporaryDirectory: sender, consoleUnlocked: { true })
        let legacyHostExtensions = AppleSessionExtensions()
        let legacyViewer = AppleSessionExtensions()
        legacyHostExtensions.registerOutbound(.sessionPermissions)
        legacyViewer.registerOutbound(.sessionPermissions)
        legacyViewer.registerOutbound(.sessionPDFPrint)
        legacyHost.register(in: legacyHostExtensions, allowed: { true }, localConfirmation: { true }) { _ in }
        legacyHostExtensions.beginHost(advertised: true)
        _ = try legacyHostExtensions.receive(legacyViewer.beginViewer(hostAdvertised: true)!) {
            _ = try! legacyViewer.receive($0, reply: { _ in })
        }
        legacyHost.accessChanged()
        legacyHost.startQueue()
        precondition(legacyHost.permitted && !legacyHost.queuePermitted && !legacyHost.queueActive)
        print("PDF offer, rejection, single-job admission, transfer, explicit print, revocation, failure recovery and cleanup passed")
    }

    private static func submit(_ pdf: URL, to uri: String, using test: URL) async -> Bool {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ipptool")
            process.arguments = ["-T", "1", "-q", "-f", pdf.path, uri, test.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }.value
    }

    private static func listsDestination(_ displayName: String) async -> Bool {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/lpstat")
            process.arguments = ["-e"]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return false }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let name = displayName.replacingOccurrences(of: " ", with: "_")
            return process.terminationStatus == 0 && String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
                .contains(Substring(name))
        }.value
    }
}
