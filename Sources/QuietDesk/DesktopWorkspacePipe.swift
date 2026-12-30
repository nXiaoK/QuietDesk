import Foundation

/// In-process models never cross this boundary. Both descriptors are inherited by
/// one child, independent of the account, session and remote desktop protocols.
struct WorkspaceRequest: Decodable, Sendable {
    enum Event: String, Decodable { case ready, focus, blur, close, quit, gesture, finder }
    struct Gesture: Decodable, Sendable {
        enum Kind: String, Decodable { case press, release, draw, point }
        let kind: Kind
        let token: String
        let x, y: UInt16?
        let start: Bool?
    }
    struct FinderDrop: Decodable, Sendable {
        let token: String
        let paths: [String]
    }
    let finder: FinderDrop?
    let gesture: Gesture?
    enum Kind: String, Decodable {
        case refresh, connect, inspect, transfer, moveSaved, open, answerNavigation, setPreference, focusSession, endSession, command, dismiss, dismissNotice
    }
    struct Action: Decodable, Sendable {
        let kind: Kind
        let id: String?
        let target: String?
        let after: Bool?
        let accept: Bool?
        let viewOnly: Bool?
        let page: String?
        let key: String?
        let value: Bool?
        let scope: String?
        let operation: RPC.Operation?

        var valid: Bool {
            switch kind {
            case .connect, .inspect, .transfer, .focusSession, .endSession, .dismissNotice:
                guard let id, !id.isEmpty, id.utf8.count <= 160 else { return false }
                return kind != .connect || viewOnly != nil
            case .setPreference: return key != nil && value != nil
            case .moveSaved:
                func saved(_ key: String) -> Bool {
                    key.hasPrefix("s:") && UUID(uuidString: String(key.dropFirst(2))) != nil
                }
                guard let id, let target, after != nil else { return false }
                return id != target && saved(id) && saved(target)
            case .open: return page != nil
            case .answerNavigation: return id.flatMap(UUID.init(uuidString:)) != nil && accept != nil
            case .command:
                guard scope.flatMap(UUID.init(uuidString:)) != nil, let operation else { return false }
                if case .dial(let input) = operation {
                    return input.port > 0 && input.secret.utf8.count <= 512 && input.target.utf8.count <= 512 &&
                        input.target.rangeOfCharacter(from: .controlCharacters) == nil && input.secret.rangeOfCharacter(from: .controlCharacters) == nil &&
                        (input.kind != .address || !input.target.contains("://"))
                }
                return true
            case .refresh, .dismiss: return true
            }
        }
    }
    let id: UInt64?
    let action: Action?
    let event: Event?
}

struct WorkspaceFrameReader {
    private var pending = Data()

    mutating func consume(_ bytes: Data, deliver: (WorkspaceRequest) -> Void) throws {
        pending.append(bytes)
        while let end = pending.firstIndex(of: 10) {
            guard end - pending.startIndex <= 8192 else { throw CocoaError(.fileReadCorruptFile) }
            let request = try JSONDecoder().decode(WorkspaceRequest.self, from: pending[..<end])
            pending.removeSubrange(...end)
            guard (request.event == .finder) == (request.finder != nil),
                  (request.event == .gesture) == (request.gesture != nil),
                  (request.event != nil && request.id == nil && request.action == nil)
                    || (request.event == nil && request.id != nil && request.action != nil) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            deliver(request)
        }
        if pending.count > 8192 { throw CocoaError(.fileReadCorruptFile) }
    }
}

@MainActor
final class DesktopWorkspacePipe {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let writes = DispatchQueue(label: "local.quietdesk.workspace.write")
    private var closed = false
    private let receive: @MainActor (WorkspaceRequest) -> Void
    private let disconnected: @MainActor () -> Void

    init(executable: URL, receive: @escaping @MainActor (WorkspaceRequest) -> Void, disconnected: @escaping @MainActor () -> Void) throws {
        self.receive = receive
        self.disconnected = disconnected
        process.executableURL = executable
        process.arguments = ["--workspace"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // A failed renderer must not terminate an active sharing or viewing session.
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw CocoaError(.fileWriteUnknown)
        }
        try process.run()
        let reader = output.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var frames = WorkspaceFrameReader()
            do {
                // A pipe request can be much shorter than the buffer. Waiting to
                // fill it deadlocks the child, which is waiting for our reply.
                var buffer = [UInt8](repeating: 0, count: 8192)
                while true {
                    let count = Darwin.read(reader.fileDescriptor, &buffer, buffer.count)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { break }
                    try frames.consume(Data(buffer.prefix(count))) { message in
                        DispatchQueue.main.async { [weak self] in self?.accept(message) }
                    }
                }
            } catch { /* EOF and malformed messages both terminate this workspace connection. */ }
            DispatchQueue.main.async { [weak self] in self?.fail() }
        }
    }

    private func accept(_ request: WorkspaceRequest) {
        if !closed { receive(request) }
    }

    private func fail() {
        guard !closed else { return }
        shutdown()
        disconnected()
    }

    func send<T: Encodable>(_ value: T) {
        guard !closed else { return }
        guard var frame = try? JSONEncoder().encode(value), frame.count <= 4 * 1024 * 1024 else {
            fail()
            return
        }
        frame.append(10)
        let writer = input.fileHandleForWriting
        writes.async { [weak self, frame] in
            do { try writer.write(contentsOf: frame) }
            catch { DispatchQueue.main.async { [weak self] in self?.fail() } }
        }
    }

    func shutdown() {
        guard !closed else { return }
        send(["window": "exit"])
        closed = true
        let writer = input.fileHandleForWriting
        writes.async { try? writer.close() }
        let child = process
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if child.isRunning { child.terminate() }
        }
    }
}
