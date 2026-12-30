import Foundation

extension Hello {
    /// The bootstrap size only reserves a decoder surface. There is no display or video until the
    /// first selection. DisplayControl subsequently carries the selected application's real size.
    public static func applicationPicker(name: String, settings: StreamSettings, canControl: Bool,
                                         deviceID: UUID?, relayDeviceID: UUID? = nil,
                                         hevc: Bool = false, hevc444: Bool = false) -> Hello {
        var hello = Hello(name: name, width: 640, height: 480, settings: settings.legacyCompatible,
                          canControl: canControl, inputActions: nil, clipboardSync: nil,
                          preferredSettings: settings.extendedCompatible, deviceID: deviceID,
                          highRefreshVideoSettings: true, preferredHighRefreshSettings: settings.highRefreshCompatible,
                          sessionPause: true, mediaTransportV1: true, relayTransportV1: true,
                          relayDeviceID: relayDeviceID, adaptiveVideoV1: true,
                          higherFrameRateVideoV1: true, preferredHigherFrameRateSettings: settings,
                          sessionTerminationV1: true, hevcVideoV1: hevc ? true : nil,
                          hevc444VideoV1: hevc444 ? true : nil, trackpadGesturesV1: true,
                          typeTextV1: true, videoViewportV1: true, hostPlatform: "macos",
                          capabilityNegotiationV1: true)
        hello.applicationOnlyV1 = true
        hello.applicationInputActionsV1 = true
        return hello
    }

    public var supportsApplicationInputActions: Bool {
        applicationInputActionsV1 == true && hostPlatform == "macos" && capabilityNegotiationV1 == true
    }

    public var supportsInputActions: Bool {
        inputActions == true || (applicationOnlyV1 == true && supportsApplicationInputActions)
    }

    public var providesDisplayState: Bool { displaySwitchingV1 == true || applicationOnlyV1 == true }

    public func validateApplicationMode(requested: Bool) throws {
        guard !requested || applicationOnlyV1 == true else {
            throw DeskError.invalid("对端不支持仅应用模式，已停止连接")
        }
        try validate()
    }
}

extension SessionCapabilities {
    public static let applicationOnlySet: Set<SessionCapability> = [
        .applicationOnly, .remoteApplication, .sessionPermissions, .qualityPreset, .directPaste, .applicationCandidates, .applicationText
    ]

    public var supportsApplicationOnly: Bool {
        negotiated.isSuperset(of: [.sessionPermissions, .remoteApplication, .applicationOnly])
    }
}

/// IDs in a catalog are opaque, local to a connection and replaced on refresh.
/// The key can only rank favorites. It is never accepted in place of a catalog ID.
public struct RemoteApplication: Codable, Equatable, Identifiable, Sendable {
    public struct Window: Codable, Equatable, Identifiable, Sendable {
        public let id: UUID
        public let title: String
        /// Only present for a running window that needs an explicit activation to become visible.
        public let requiresRestore: Bool?

        public init(id: UUID = UUID(), title: String, requiresRestore: Bool = false) {
            self.id = id
            self.title = title
            self.requiresRestore = requiresRestore ? true : nil
        }
    }

    public let id: UUID
    public let name: String
    public let key: String
    public let windows: [Window]
    /// A locally registered application without an open window can be launched by a controller.
    public var requiresLaunch: Bool { windows.isEmpty }

    #if os(macOS)
    public enum PickerAction: Equatable {
        case confirmLaunch, open(Window), chooseWindow
    }

    public var pickerAction: PickerAction {
        if let only = windows.first, windows.count == 1 { return .open(only) }
        return windows.isEmpty ? .confirmLaunch : .chooseWindow
    }
    #endif

    public func requiresRestore(_ window: Window?) -> Bool {
        if let window { return window.requiresRestore == true }
        return !windows.isEmpty && windows.allSatisfy { $0.requiresRestore == true }
    }

    public init(id: UUID = UUID(), name: String, key: String, windows: [Window]) {
        self.id = id
        self.name = name
        self.key = key
        self.windows = windows
    }
}

public struct RemoteApplicationSelection: Codable, Equatable, Sendable {
    public let epoch: UUID
    public let name: String
    public let windowTitle: String?
    public let focused: Bool

    public init(epoch: UUID = UUID(), name: String, windowTitle: String?, focused: Bool) {
        self.epoch = epoch
        self.name = name
        self.windowTitle = windowTitle
        self.focused = focused
    }
}

public struct RemoteApplicationRequest: Codable, Equatable, Sendable {
    public enum Operation: String, Codable, Sendable { case list, dismiss, select, desktop }
    public let operation: Operation
    public let id: UUID
    public let applicationID: UUID?
    public let windowID: UUID?

    /// Only a controller may explicitly request focus or launch. A view-only selection is passive.
    public let activate: Bool?

    public init(_ operation: Operation, id: UUID = UUID(), applicationID: UUID? = nil, windowID: UUID? = nil,
                activate: Bool? = nil) {
        self.operation = operation
        self.id = id
        self.applicationID = applicationID
        self.windowID = windowID
        self.activate = activate
    }

    private func validate() throws {
        guard operation == .select ? applicationID != nil : applicationID == nil && windowID == nil && activate == nil else {
            throw DeskError.invalid("远程应用请求字段无效")
        }
    }

    public func message() throws -> Message {
        try validate()
        return try Wire.json(.remoteApplication, self)
    }

    public static func read(_ payload: Data) throws -> Self {
        let value = try Wire.readJSON(Self.self, payload)
        try value.validate()
        return value
    }
}

public struct RemoteApplicationResponse: Codable, Equatable, Sendable {
    public static let maximumBytes = 192 * 1024
    public static let maximumApplications = 96
    public static let maximumWindows = 192
    public static let maximumThumbnailBytes = 24 * 1024
    public static let maximumLabelBytes = 256

    public enum Operation: String, Codable, Sendable { case catalog, thumbnail, state, failure }
    public let operation: Operation
    public let id: UUID?
    public let applications: [RemoteApplication]?
    public let windowID: UUID?
    public let jpeg: Data?
    public let selection: RemoteApplicationSelection?
    public let error: String?

    private init(_ operation: Operation, id: UUID?, applications: [RemoteApplication]? = nil,
                 windowID: UUID? = nil, jpeg: Data? = nil, selection: RemoteApplicationSelection? = nil,
                 error: String? = nil) {
        self.operation = operation
        self.id = id
        self.applications = applications
        self.windowID = windowID
        self.jpeg = jpeg
        self.selection = selection
        self.error = error
    }

    public static func catalog(_ applications: [RemoteApplication], id: UUID) -> Self {
        Self(.catalog, id: id, applications: applications)
    }

    public static func thumbnail(_ jpeg: Data, windowID: UUID, id: UUID) -> Self {
        Self(.thumbnail, id: id, windowID: windowID, jpeg: jpeg)
    }

    /// A nil ID is a live update to an existing selection. Only an explicit desktop reply may clear it.
    public static func state(_ selection: RemoteApplicationSelection?, id: UUID?) -> Self {
        Self(.state, id: id, selection: selection)
    }

    public static func failure(_ error: String, id: UUID) -> Self {
        Self(.failure, id: id, error: error)
    }

    public func message() throws -> Message {
        try validate()
        let result = try Wire.json(.remoteApplication, self)
        guard result.payload.count <= Self.maximumBytes else { throw DeskError.invalid("远程应用列表过大") }
        return result
    }

    public static func read(_ payload: Data) throws -> Self {
        guard payload.count <= maximumBytes else { throw DeskError.invalid("远程应用消息过大") }
        let value = try JSONDecoder().decode(Self.self, from: payload)
        try value.validate()
        return value
    }

    private func validate() throws {
        let invalid = DeskError.invalid("远程应用消息字段无效")
        func label(_ text: String) -> Bool {
            text.utf8.count <= Self.maximumLabelBytes
                && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && text.rangeOfCharacter(from: .controlCharacters) == nil
        }
        guard (operation == .catalog) == (applications != nil),
              (operation == .thumbnail) == (jpeg != nil), (jpeg != nil) == (windowID != nil),
              (operation == .failure) == (error != nil),
              operation == .state ? (id != nil || selection != nil) : (id != nil && selection == nil)
        else { throw invalid }
        if let applications {
            var ids = Set<UUID>()
            var windows = 0
            guard applications.count <= Self.maximumApplications else { throw invalid }
            for app in applications {
                windows += app.windows.count
                guard windows <= Self.maximumWindows, ids.insert(app.id).inserted,
                      label(app.name), app.key.utf8.count == 32,
                      app.key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw invalid }
                for window in app.windows {
                    guard ids.insert(window.id).inserted, label(window.title) else { throw invalid }
                }
            }
        }
        if let jpeg, !(1...Self.maximumThumbnailBytes).contains(jpeg.count) { throw invalid }
        if let selection, !label(selection.name) || selection.windowTitle.map(label) == false { throw invalid }
        if let error, !label(error) { throw invalid }
    }
}
