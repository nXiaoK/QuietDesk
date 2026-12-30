import Darwin
import Foundation
import QuietDeskCore

/// A single invitation owns one helper. EOF asks it to close the invitation using the same credential.
final class GuestHelper: @unchecked Sendable {
    struct Failure: Decodable, LocalizedError {
        let code: String
        let message: String
        let retryAfter: Int?

        var errorDescription: String? { message }
    }

    private struct Reply<Value: Decodable>: Decodable {
        let result: Value?
        let error: Failure?
    }

    struct Open: Encodable {
        #if QUIETDESK_FIXTURE
        let server: String
        init(server: String = OfficialAccount.origin) { self.server = server }
        #else
        let server = OfficialAccount.origin
        #endif
    }
    struct New: Encodable { let new = true }

    private let queue = DispatchQueue(label: "quietdesk.assist.helper")
    private let process = Process()
    private let input: FileHandle
    private let output: FileHandle
    private var buffer = Data()
    private var closed = false

    init(executable: URL) throws {
        let stdin = Pipe()
        let stdout = Pipe()
        input = stdin.fileHandleForWriting
        output = stdout.fileHandleForReading
        process.executableURL = executable
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    func request<Value: Decodable>(_ request: some Encodable) async throws -> Value {
        var line = try JSONEncoder().encode(request)
        line.append(10)
        let message = line
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result {
                    guard !closed else { throw CancellationError() }
                    try input.write(contentsOf: message)
                    let reply = try JSONDecoder().decode(Reply<Value>.self, from: readLine())
                    if let error = reply.error { throw error }
                    guard let result = reply.result else { throw Self.disconnected }
                    return result
                })
            }
        }
    }

    func close() {
        queue.async { [self] in
            guard !closed else { return }
            closed = true
            try? input.close()
            process.waitUntilExit()
            try? output.close()
            buffer.removeAll()
        }
    }

    private func readLine() throws -> Data {
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.count < 64 * 1024 {
            if let end = buffer.firstIndex(of: 10) {
                let line = Data(buffer.prefix(upTo: end))
                buffer.removeSubrange(...end)
                return line
            }
            let count = chunk.withUnsafeMutableBytes { Darwin.read(output.fileDescriptor, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            buffer.append(contentsOf: chunk.prefix(count))
        }
        throw Self.disconnected
    }

    private static let disconnected = DeskError.invalid("临时协助辅助程序已断开")
}
