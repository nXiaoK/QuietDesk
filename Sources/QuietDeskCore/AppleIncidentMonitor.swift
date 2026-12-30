import CryptoKit
import Foundation
import MetricKit

/// A local consent boundary and a delivery cursor. Neither is part of the
/// incident sent to the account service.
struct AppleIncidentWindow: Codable, Equatable, Sendable {
    private let fingerprint: Data
    let since: Date
    private var through: Date?

    init(revision: String, saved: Data?, now: Date) {
        let hash = Data(SHA256.hash(data: Data(revision.utf8)))
        if let saved, let old = try? JSONDecoder().decode(Self.self, from: saved),
           old.fingerprint == hash, old.since <= now, (old.through ?? old.since) >= old.since,
           (old.through ?? old.since) <= now {
            self = old
        } else {
            fingerprint = hash
            since = now
        }
    }

    mutating func claim(_ items: [AppleIncidentSample], now: Date, version: String, build: UInt32) -> AppleIncidentSample? {
        let eligible = items.filter {
            $0.version == version && $0.build == build && $0.begin >= since && $0.begin <= $0.end &&
            $0.end <= now && now.timeIntervalSince($0.begin) < 14 * 86_400 &&
            $0.end > (through ?? since)
        }
        // One attempt per delivery. Prefer a crash to other diagnostics
        // in the same interval. Never create a queue of old incidents.
        guard let newest = eligible.max(by: { $0.end < $1.end }) else { return nil }
        through = newest.end
        return eligible.first(where: { $0.end == newest.end && $0.kind == .crash }) ?? newest
    }
}

struct AppleIncidentSample: Sendable {
    enum Kind: String, Encodable, Sendable {
        case crash = "nativeCrash"
        case hang = "notResponding"
    }
    let begin, end: Date
    let version: String
    let build: UInt32
    let kind: Kind
    let architecture: String

    func send(revision: String, through bridge: any AccountKernelBridge) async {
        struct Incident: Encodable {
            let version: String
            let build: UInt32
            let arch: String
            let kind: Kind
            let role = "app"
            let stage = "app"
            let reason = "unknown"
        }
        struct Request: Encodable { let revision: String; let incident: Incident }
        struct Receipt: Decodable { let ok: Bool }
        let arch: String
        switch architecture.lowercased() {
        case "arm64", "arm64e": arch = "arm64"
        case "x86_64", "x86_64h": arch = "x64"
        default: arch = "unknown"
        }
        let incident = Incident(version: version, build: build, arch: arch, kind: kind)
        let _: Receipt? = try? await bridge.call("account.telemetry.send", params: Request(revision: revision, incident: incident))
    }
}

/// Reduce framework objects on the delivery thread. Never serialize a
/// payload or access exception descriptions, device details or call stacks.
private final class IncidentSubscriber: NSObject, MXMetricManagerSubscriber, Sendable {
    let receive: @Sendable ([AppleIncidentSample]) -> Void

    init(receive: @escaping @Sendable ([AppleIncidentSample]) -> Void) { self.receive = receive }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        var samples = [AppleIncidentSample]()
        for payload in payloads {
            func append(_ diagnostic: MXDiagnostic, kind: AppleIncidentSample.Kind) {
                let metadata = diagnostic.metaData
                guard let build = UInt32(metadata.applicationBuildVersion) else { return }
                #if compiler(>=6.2)
                if #available(macOS 26, iOS 26, *), metadata.bundleIdentifier != Bundle.main.bundleIdentifier { return }
                #endif
                samples.append(.init(begin: payload.timeStampBegin, end: payload.timeStampEnd,
                                     version: diagnostic.applicationVersion, build: build,
                                     kind: kind, architecture: metadata.platformArchitecture))
            }
            payload.crashDiagnostics?.forEach { append($0, kind: .crash) }
            payload.hangDiagnostics?.forEach { append($0, kind: .hang) }
        }
        if !samples.isEmpty { receive(samples) }
    }
}

@MainActor
public final class AppleIncidentMonitor {
    private let defaults: UserDefaults
    private static let key = "account.incidentWindow.v1"
    private var observer: IncidentSubscriber?
    private var preference: AccountTelemetry?
    private var window: AppleIncidentWindow?
    private var upload: Task<Void, Never>?

    public init(defaults: UserDefaults) { self.defaults = defaults }

    deinit {
        if let observer { MXMetricManager.shared.remove(observer) }
        upload?.cancel()
    }

    public func reconcile(_ state: AccountStateSnapshot, through bridge: any AccountKernelBridge) {
        let next = AccountTelemetry(state).flatMap { $0.enabled && state.server.features.clientIncidents == true ? $0 : nil }
        if (state.phase == .loggedOut || state.phase == .loggedIn && (state.telemetryRevision ?? "").isEmpty),
           defaults.object(forKey: Self.key) != nil {
            defaults.removeObject(forKey: Self.key)
        }
        guard next != preference else { return }
        if let observer { MXMetricManager.shared.remove(observer) }
        observer = nil
        upload?.cancel()
        upload = nil
        preference = next
        window = nil
        guard let next, let revision = state.telemetryRevision,
              let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let buildText = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let build = UInt32(buildText) else { return }
        let now = Date()
        let ready = AppleIncidentWindow(revision: revision, saved: defaults.data(forKey: Self.key), now: now)
        window = ready
        persist()
        let subscriber = IncidentSubscriber { [weak self] samples in
            Task { @MainActor [weak self] in
                guard let self, self.preference == next,
                      let sample = self.window?.claim(samples, now: Date(), version: version, build: build) else { return }
                self.persist()
                self.upload = Task {
                    guard !Task.isCancelled else { return }
                    await sample.send(revision: revision, through: bridge)
                }
            }
        }
        observer = subscriber
        MXMetricManager.shared.add(subscriber)
        // A crash can be delivered before the account kernel has resumed.
        // The saved consent window is required even for past OS deliveries.
        if ready.since < now {
            Task.detached(priority: .utility) { [weak subscriber] in
                subscriber?.didReceive(MXMetricManager.shared.pastDiagnosticPayloads)
            }
        }
    }

    private func persist() {
        if let window, let data = try? JSONEncoder().encode(window) { defaults.set(data, forKey: Self.key) }
    }
}
