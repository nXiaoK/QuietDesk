import Foundation
import PDFKit

/// One local IPP destination for one explicitly armed session. CUPS handles the
/// wire protocol, and its job state distinguishes a closed PDF from a partial spool file.
@MainActor
final class MacPrintIngress {
    struct Job {
        let file: URL
        let temporaryDirectory: URL
        let pdf: PDFDocument
        let media: String?
        let sides: String?
    }

    enum Failure: Error { case unavailable, expired, invalidJob }

    let name: String
    let uri: String
    private let spool: URL
    private let root: URL
    private let process = Process()
    private let lifetime = Pipe()
    private var task: Task<Void, Never>?

    init(root: URL, port: UInt16 = UInt16.random(in: 49152...65535)) throws {
        self.root = root
        name = "QuietDesk PDF \(UUID().uuidString.prefix(8))"
        uri = "ipp://localhost:\(port)/ipp/print"
        spool = root.appendingPathComponent("QuietDeskIPP-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: spool, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            try Self.jobQuery.write(to: spool.appendingPathComponent("jobs.test"), atomically: true, encoding: .utf8)
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            // EOF also stops the listener and deletes its spool if QuietDesk exits.
            // The child executes a fixed no-op for accepted PDFs.
            process.arguments = ["-c", """
                umask 077
                ulimit -f 65536 || exit 1
                /usr/bin/ippeveprinter --no-web-forms -n localhost -p "$1" -r _print \\
                    -d "$2" -k -c /usr/bin/true -f application/pdf -2 "$3" </dev/null &
                child=$!
                trap 'kill "$child" 2>/dev/null; wait "$child" 2>/dev/null; /bin/rm -rf -- "$2"' EXIT
                read -r unused
                """, "quietdesk-print", String(port), spool.path, name]
            process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C", "HOME": spool.path]
            process.standardInput = lifetime
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
        } catch {
            try? FileManager.default.removeItem(at: spool)
            throw error
        }
    }

    func watch(allowed: @escaping () -> Bool, ready: @escaping () -> Void,
               completion: @escaping (Result<Job, Error>) -> Void) {
        let uri = self.uri
        let spool = self.spool
        let name = self.name
        task = Task { [weak self] in
            let start = ContinuousClock.now
            var readySent = false
            do {
                while ContinuousClock.now - start < .seconds(120) {
                    try await Task.sleep(for: .milliseconds(350))
                    guard allowed() else { throw CancellationError() }
                    let attributes = await Task.detached { Self.readJobs(uri: uri, spool: spool, name: name) }.value
                    try Task.checkCancellation()
                    guard allowed() else { throw CancellationError() }
                    guard let self else { return }
                    guard let attributes else {
                        if readySent || ContinuousClock.now - start > .seconds(4) { throw Failure.unavailable }
                        continue
                    }
                    if !readySent { readySent = true; ready() }
                    if let job = attributes.first(where: { $0.state == 9 }) {
                        let captured = try self.capture(job)
                        self.stop()
                        completion(.success(captured))
                        return
                    }
                    if attributes.contains(where: { $0.state == 7 || $0.state == 8 }) { throw Failure.invalidJob }
                }
                throw Failure.expired
            } catch {
                guard !Task.isCancelled else { return }
                self?.stop()
                completion(.failure(error))
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        try? lifetime.fileHandleForWriting.close()
    }

    deinit {
        task?.cancel()
        try? lifetime.fileHandleForWriting.close()
    }

    private struct Attributes: Sendable {
        let id: Int
        let state: Int
        let media: String?
        let sides: String?
    }

    nonisolated private static func readJobs(uri: String, spool: URL, name: String) -> [Attributes]? {
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/usr/bin/ipptool")
        probe.arguments = ["-T", "1", "-X", "-d", "expected=\(name)", uri,
                           spool.appendingPathComponent("jobs.test").path]
        probe.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C", "HOME": spool.path]
        let output = Pipe()
        probe.standardOutput = output
        probe.standardError = FileHandle.nullDevice
        do { try probe.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        probe.waitUntilExit()
        guard probe.terminationStatus == 0,
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let tests = plist["Tests"] as? [[String: Any]],
              let groups = tests.last?["ResponseAttributes"] as? [[String: Any]] else { return nil }
        return groups.compactMap { group in
            guard let id = group["job-id"] as? Int, let state = group["job-state"] as? Int else { return nil }
            return Attributes(id: id, state: state, media: group["media"] as? String, sides: group["sides"] as? String)
        }
    }

    private func capture(_ attributes: Attributes) throws -> Job {
        let files = FileManager.default
        let names = try files.contentsOfDirectory(atPath: spool.path)
        let matches = names.filter { $0.hasPrefix("\(attributes.id)-") && $0.hasSuffix(".pdf") }
        guard matches.count == 1, let name = matches.first else { throw Failure.invalidJob }
        let source = spool.appendingPathComponent(name)
        let properties = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink == false,
              let bytes = properties.fileSize, bytes > 0, UInt64(bytes) <= MacSessionPDFPrint.maximumBytes else {
            throw Failure.invalidJob
        }
        let directory = root.appendingPathComponent("QuietDeskIPPReview-\(UUID())", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("Print Job.pdf")
        do {
            try files.moveItem(at: source, to: file)
            guard let pdf = PDFDocument(url: file), !pdf.isLocked, pdf.allowsPrinting, pdf.pageCount > 0 else {
                throw Failure.invalidJob
            }
            return Job(file: file, temporaryDirectory: directory, pdf: pdf, media: attributes.media, sides: attributes.sides)
        } catch {
            try? files.removeItem(at: directory)
            throw error
        }
    }

    private static let jobQuery = """
        {
          OPERATION Get-Printer-Attributes
          GROUP operation-attributes-tag
          ATTR charset attributes-charset utf-8
          ATTR language attributes-natural-language en
          ATTR uri printer-uri $uri
          ATTR keyword requested-attributes printer-name
          STATUS successful-ok
          EXPECT printer-name WITH-VALUE "$expected"
        }
        {
          OPERATION Get-Jobs
          GROUP operation-attributes-tag
          ATTR charset attributes-charset utf-8
          ATTR language attributes-natural-language en
          ATTR uri printer-uri $uri
          ATTR keyword which-jobs completed
          ATTR keyword requested-attributes job-id,job-state,media,sides
          ATTR integer limit 1
          STATUS successful-ok
        }
        """
}
