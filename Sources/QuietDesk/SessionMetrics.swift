import Foundation
import Observation
import QuietDeskCore

/// Live display values for one DeskModel. Reading a metric tracks just that value in SwiftUI.
@MainActor
@Observable
final class SessionMetrics {
    var videoSwitchPending = false
    var traffic = "0.00 Mbps"
    /// What the current viewer connection has sent and received on all of its channels, for the full-screen status;
    /// empty until the host's hello, and an automatic reconnect starts a new count like `connectedSince`.
    var sessionTraffic = ""
    var frameRate = "0 fps"
    var roundTrip: Double?
    var usage: AccountExchangeRelay.Usage?
    var latency: String {
        roundTrip.map { String(format: $0 < 10 ? "%.1f ms" : "%.0f ms", $0) } ?? ""
    }
}
