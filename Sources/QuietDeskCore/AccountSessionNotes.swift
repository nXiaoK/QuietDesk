import Foundation

/// The account service accepts note requests only for this signed-in installation.
public struct AccountSessionNotes: Hashable, Sendable {
    public enum Action: String, Encodable, Sendable {
        case list, allow, send, open, cancel, delete
    }

    public struct Note: Decodable, Identifiable, Sendable {
        public let session: String
        public let deviceName: String
        public let deviceNid: Int
        public let direction: String
        public let state: String
        public let body: String?
        public var id: String { session }
        public var incoming: Bool { direction == "incoming" }
    }

    private let server: String
    private let account: UUID
    private let device: UUID
    private let directoryEpoch: UInt64?

    public init?(_ snapshot: AccountStateSnapshot?) {
        guard let snapshot, snapshot.phase == .loggedIn, let account = snapshot.account,
              !snapshot.server.url.isEmpty, snapshot.server.features.sessionNotes == true else { return nil }
        server = snapshot.server.url
        self.account = account.id
        device = snapshot.device.uuid
        directoryEpoch = snapshot.directoryEpoch
    }

    private struct Request: Encodable {
        let action: Action
        let session: String?
        let body: String?
    }

    private struct Parameters: Encodable {
        let server: String
        let account: String
        let device: String
        let directoryEpoch: UInt64?
        let request: Request
    }

    private struct Response: Decodable {
        let notes: [Note]?
    }

    public func call(_ bridge: any AccountKernelBridge, action: Action, session: String? = nil,
                     body: String? = nil) async throws -> [Note] {
        try Task.checkCancellation()
        let params = Parameters(server: server, account: account.uuidString.lowercased(),
                                device: device.uuidString.lowercased(), directoryEpoch: directoryEpoch,
                                request: Request(action: action, session: session, body: body))
        let response: Response = try await bridge.call("account.sessionNotes", params: params)
        try Task.checkCancellation()
        return response.notes ?? []
    }
}
