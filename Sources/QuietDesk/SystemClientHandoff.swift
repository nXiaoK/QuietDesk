import AppKit
import Network

enum SystemClientService: String, CaseIterable, Identifiable {
    case rdp = "RDP"
    case vnc = "VNC"
    case ssh = "SSH"

    var id: Self { self }
    var defaultPort: UInt16 {
        switch self {
        case .rdp: 3389
        case .vnc: 5900
        case .ssh: 22
        }
    }

    var clientName: String {
        switch self {
        case .rdp: "Windows App"
        case .vnc: "屏幕共享"
        case .ssh: "终端"
        }
    }

    fileprivate var bundleIdentifier: String {
        switch self {
        case .rdp: "com.microsoft.rdc.macos"
        case .vnc: "com.apple.ScreenSharing"
        case .ssh: "com.apple.Terminal"
        }
    }
}

struct SystemClientTarget {
    let service: SystemClientService
    let host: String
    let port: UInt16
    let user: String?

    init(service: SystemClientService, host: String, port: String, user: String) throws {
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let ipv6 = address.hasPrefix("[") && address.hasSuffix("]") ? String(address.dropFirst().dropLast()) : address
        if !ipv6.contains("%"), let ip = IPv6Address(ipv6) {
            self.host = ip.debugDescription.lowercased()
        } else if let ip = IPv4Address(address) {
            self.host = ip.debugDescription
        } else if Self.isHostname(address) {
            self.host = address.lowercased()
        } else {
            throw HandoffError("请输入一个域名、IPv4 或 IPv6 地址，端口请单独填写。")
        }

        let port = port.trimmingCharacters(in: .whitespacesAndNewlines)
        if port.isEmpty {
            self.port = service.defaultPort
        } else {
            guard port.utf8.allSatisfy({ (48...57).contains($0) }), let parsed = UInt16(port), parsed > 0 else {
                throw HandoffError("请输入 1 至 65535 之间的端口。")
            }
            self.port = parsed
        }

        let user = user.trimmingCharacters(in: .whitespacesAndNewlines)
        if service == .ssh && !user.isEmpty {
            guard let first = user.utf8.first, Self.isAlphanumeric(first) || first == 95,
                  user.utf8.count <= 255, user.utf8.allSatisfy({ Self.isAlphanumeric($0) || [45, 46, 95].contains($0) }) else {
                throw HandoffError("SSH 用户名仅支持英文字母、数字、点、下划线和短横线。")
            }
            self.user = user
        } else {
            self.user = nil
        }
        self.service = service
    }

    private static func isAlpha(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte)
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        isAlpha(byte) || (48...57).contains(byte)
    }

    private static func isHostname(_ address: String) -> Bool {
        let name = address.hasSuffix(".") ? address.dropLast() : address[...]
        return name.utf8.count <= 253 && name.utf8.contains(where: isAlpha)
            && name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
                guard let first = label.utf8.first, let last = label.utf8.last else { return false }
                return label.utf8.count <= 63 && isAlphanumeric(first) && isAlphanumeric(last)
                    && label.utf8.allSatisfy { isAlphanumeric($0) || $0 == 45 }
            }
    }

    private var authority: String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    @MainActor
    func open() async throws {
        let workspace = NSWorkspace.shared
        guard let application = workspace.urlForApplication(withBundleIdentifier: service.bundleIdentifier) else {
            throw HandoffError("找不到\(service.clientName)。")
        }

        do {
            let options = NSWorkspace.OpenConfiguration()
            options.promptsUserIfNeeded = false
            switch service {
            case .rdp:
                // Foundation cannot open the client's legacy rdp:// address syntax losslessly.
                let settings = "full address:s:\(authority)\r\nauthentication level:i:2\r\n"
                try await openDocument("Connection.rdp", contents: settings, permissions: 0o600, in: application, options: options)
            case .vnc:
                guard let url = URL(string: "vnc://\(authority)") else {
                    throw HandoffError("无法构造客户端连接地址。")
                }
                _ = try await workspace.open([url], withApplicationAt: application, configuration: options)
            case .ssh:
                // Terminal's ssh:// handler drops bracketed IPv6 targets. Launch system SSH in its own Terminal window.
                let login = user.map { " -l '\($0)'" } ?? ""
                let script = """
                    #!/bin/sh
                    exec /usr/bin/ssh -o StrictHostKeyChecking=ask -o PermitLocalCommand=no -o RemoteCommand=none -p \(port)\(login) -- '\(host)'

                    """
                try await openDocument("Connection.command", contents: script, permissions: 0o700, in: application, options: options)
            }
        } catch {
            throw HandoffError("无法打开\(service.clientName)。请检查系统客户端是否可用。")
        }
    }

    @MainActor
    private func openDocument(_ name: String, contents: String, permissions: Int, in application: URL,
                              options: NSWorkspace.OpenConfiguration) async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("quietdesk-client-\(UUID())", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let file = directory.appendingPathComponent(name)
            try contents.write(to: file, atomically: true, encoding: .utf8)
            try files.setAttributes([.posixPermissions: permissions], ofItemAtPath: file.path)
            _ = try await NSWorkspace.shared.open([file], withApplicationAt: application, configuration: options)
        } catch {
            try? files.removeItem(at: directory)
            throw error
        }
        // Launch Services can report delivery before the client reads the file.
        Task {
            try? await Task.sleep(for: .seconds(15))
            try? files.removeItem(at: directory)
        }
    }

}

private struct HandoffError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
