#if os(macOS)
import Darwin
import Foundation

/// Presents the separately installed QuietDesk Assist app and observes one local assistance instance.
public actor AssistanceHost {
    public static let contractVersion = 1

    public enum State: String, Sendable {
        case ready, starting, waiting, confirmation, approved, connected
        case denied, revoked, expired, ended, closed, unknown
    }

    public enum LaunchError: Error {
        case missingApplication
        case incompatibleApplication
    }

    private let input: FileHandle
    private let output: FileHandle
    private let process: Process
    private var closed = false
    private var pendingCommand: UInt8?
    private var partialReply = Data()

    public init(application: URL) throws {
        guard let bundle = Bundle(url: application), let executable = bundle.executableURL else {
            throw LaunchError.missingApplication
        }
        // A legacy application must not be launched in an unrecognized host mode.
        guard bundle.object(forInfoDictionaryKey: "QuietDeskHostSDKVersion") as? Int == Self.contractVersion else {
            throw LaunchError.incompatibleApplication
        }

        let stdin = Pipe()
        let stdout = Pipe()
        // The panel can exit between a liveness check and a write.
        guard fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--host-sdk-v1"]
        process.standardInput = stdin
        process.standardOutput = stdout
        try process.run()
        input = stdin.fileHandleForWriting
        output = stdout.fileHandleForReading
        self.process = process
    }

    deinit {
        try? input.close()
        try? output.close()
    }

    /// Brings the user-visible start or approval panel to the foreground.
    @discardableResult
    public func present() -> State { exchange(80) }

    /// Reads the current invitation state without returning invitation or session credentials.
    public func status() -> State { exchange(83) }

    /// Stops local sharing before returning. A disconnected app reports closed.
    @discardableResult
    public func end() -> State {
        let state = exchange(69)
        closePipes()
        return state
    }

    private func exchange(_ command: UInt8) -> State {
        guard !closed, process.isRunning else { return .closed }
        do {
            let deadline = ContinuousClock.now + .seconds(4)
            let ending = command == 69
            if ending { try input.write(contentsOf: Data([command])) }
            if let previous = pendingCommand {
                guard let state = try readReply(until: deadline) else { return ending ? .closed : .unknown }
                if previous == command { return state }
            }
            if !ending { try input.write(contentsOf: Data([command])) }
            pendingCommand = command
            return try readReply(until: deadline) ?? (ending ? .closed : .unknown)
        } catch {}
        closePipes()
        return .closed
    }

    private func readReply(until deadline: ContinuousClock.Instant) throws -> State? {
        while partialReply.count < 64 {
            if ContinuousClock.now >= deadline { return nil }
            var ready = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let result = poll(&ready, 1, 100)
            if result == 0 || (result < 0 && errno == EINTR) { continue }
            guard result > 0, ready.revents & Int16(POLLIN) != 0,
                  let byte = try output.read(upToCount: 1)?.first else { throw CocoaError(.fileReadUnknown) }
            if byte == 10 {
                let value = try JSONDecoder().decode(String.self, from: partialReply)
                partialReply.removeAll(keepingCapacity: true)
                pendingCommand = nil
                return State(rawValue: value) ?? .unknown
            }
            partialReply.append(byte)
        }
        throw CocoaError(.fileReadCorruptFile)
    }

    private func closePipes() {
        closed = true
        try? input.close()
        try? output.close()
    }
}
#endif
