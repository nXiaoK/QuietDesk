import Foundation

/// Owned by one Apple control connection. Dispatch and teardown run on the same actor as session state.
@MainActor
public final class AppleSessionExtensions {
    public struct Consent {
        public var hostAllows: Bool
        public var viewerAllows: Bool

        public init(hostAllows: Bool, viewerAllows: Bool) {
            self.hostAllows = hostAllows
            self.viewerAllows = viewerAllows
        }
    }

    private struct Handler {
        let capability: SessionCapability?
        let permits: (SessionCapabilities?) -> Bool
        let receive: (Message) throws -> Void
        let end: (() -> Void)?
    }

    private var outboundCapabilities: Set<SessionCapability> = []
    private var handlers: [MessageKind: Handler] = [:]
    /// Read by typed tool handlers on this connection after the offer exchange.
    public private(set) var capabilities: SessionCapabilities?
    private var ended = false

    public init() {}

    /// Legacy handlers own their existing admission and response semantics.
    public func registerLegacy(_ kind: MessageKind, onEnd: (() -> Void)? = nil,
                               receive: @escaping (Message) throws -> Void) {
        register(kind, Handler(capability: nil, permits: { _ in true }, receive: receive, end: onEnd))
    }

    public func register(_ kind: MessageKind, requiring capability: SessionCapability,
                         consent: @escaping () -> Consent, onEnd: (() -> Void)? = nil,
                         receive: @escaping (Message) throws -> Void) {
        register(kind, Handler(capability: capability, permits: { capabilities in
            guard let capabilities else { return false }
            let current = consent()
            return capabilities.permits(capability, hostAllows: current.hostAllows, viewerAllows: current.viewerAllows)
        }, receive: receive, end: onEnd))
    }

    private func register(_ kind: MessageKind, _ handler: Handler) {
        precondition(!ended && capabilities == nil)
        precondition(kind != .capabilityOffer && handlers[kind] == nil)
        handlers[kind] = handler
    }

    public func registerOutbound(_ capability: SessionCapability) {
        precondition(!ended && capabilities == nil)
        outboundCapabilities.insert(capability)
    }

    public func beginHost(advertised: Bool, limitingTo allowed: Set<SessionCapability>? = nil) {
        capabilities = .host(advertised: advertised, local: allowed.map(localCapabilities.intersection) ?? localCapabilities)
    }

    private var localCapabilities: Set<SessionCapability> {
        Set(handlers.values.compactMap(\.capability)).union(outboundCapabilities)
    }

    /// Outbound tools can use an existing response handler, as live quality settings do.
    public func beginViewer(hostAdvertised: Bool, outbound: Set<SessionCapability> = []) -> Message? {
        var local = localCapabilities.union(outbound)
        if local.contains(.applicationOnly) { local.formIntersection(SessionCapabilities.applicationOnlySet) }
        capabilities = .viewer(hostAdvertised: hostAdvertised, local: local)
        return capabilities?.initialOffer()
    }

    /// Returns false when the product's existing dispatcher still owns this message.
    public func receive(_ message: Message, reply: (Message) -> Void) throws -> Bool {
        guard !ended else { return true }
        if message.kind == .capabilityOffer {
            guard var negotiation = capabilities else { throw CapabilityNegotiationError.unexpected }
            let offer = try negotiation.receive(message.payload)
            capabilities = negotiation
            if let offer { reply(offer) }
            return true
        }
        guard let handler = handlers[message.kind] else { return false }
        if handler.permits(capabilities) { try handler.receive(message) }
        return true
    }

    public func end() {
        ended = true
        capabilities = nil
        let callbacks = handlers.values.compactMap(\.end)
        handlers.removeAll()
        for callback in callbacks { callback() }
    }
}
