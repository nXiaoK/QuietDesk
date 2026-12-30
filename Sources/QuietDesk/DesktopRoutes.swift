import Foundation
import QuietDeskCore

extension WorkspacePanels {
    // Bind UI selections to live device membership. A route cannot silently
    // migrate to another machine if the address book is edited in parallel.
    private func mappingDeviceID(_ machine: RemoteMachineGroup) -> String {
        rowID("mapping:" + machine.id + machine.recordIDs.map(\.uuidString).sorted().joined())
    }

    func mappingState(_ models: DeskModels) -> RPC.MappingState {
        let viewer = models.viewer
        let manager = viewer.portMappings
        let machines = viewer.portMappingMachineGroups()
        let devices = machines.map { machine in
            let choices: [RPC.OptionName] = machine.routes.map { record in
                let label = RemoteMachineGroup.routeShortLabel(for: record, relayNodeNames: viewer.relayNodeNames)
                return .init(id: record.id.uuidString, name: english ? localizedRouteLabel(label) : label)
            }
            return RPC.MappingDevice(id: mappingDeviceID(machine), name: machine.title, routes: choices,
                                     connected: viewer.hasConnectedDesktopSession(forMachine: machine))
        }
        var editor: RPC.MappingForm?
        if let id = mappingEdit {
            let rule = manager.rules.first { $0.id == id }
            let bound = rule.flatMap { viewer.machineGroup(for: $0, in: machines) }
            let preferred = mappingRecordID ?? sessionID.flatMap { models.session(for: $0)?.preferredMappingRecordID } ?? viewer.preferredMappingRecordID
            let initial = bound ?? preferred.flatMap { id in machines.first { $0.contains(recordID: id) } } ?? machines.first
            let automatic = rule.map { $0.routeMode == .automatic } ?? ((initial?.routes.count ?? 0) > 1)
            let route = automatic ? nil : (rule?.deviceID ?? initial?.primaryRecord.id)?.uuidString
            let follows = rule.map { $0.scope == .session } ?? (initial.map { viewer.hasConnectedDesktopSession(forMachine: $0) } == true)
            editor = .init(device: initial.map(mappingDeviceID) ?? "", route: route, name: rule?.name ?? "",
                           local: rule.map { String($0.localPort) } ?? "", host: rule?.target.host ?? "127.0.0.1",
                           port: rule.map { String($0.target.port) } ?? "", session: follows, editing: rule != nil)
        }
        let rules: [RPC.MappingRule] = manager.rules.map { rule in
            let status: String
            switch manager.states[rule.id] {
            case .authorizing: status = t("等待授权", "Awaiting approval")
            case .listening(let port, let count): status = t("监听 \(port) · \(count) 个连接", "Listening on \(port) · \(count) connections")
            case .targetFailed(_, let error), .failed(let error): status = error
            default: status = t("已停止", "Stopped")
            }
            let machine = viewer.machineGroup(for: rule, in: machines)
            let title = machine?.title ?? t("设备不可用", "Device unavailable")
            let detail = "\(title) · 127.0.0.1:\(rule.localPort) → \(rule.target.mappingAddress)"
            let label = manager.activeRouteLabels[rule.id].map { " · " + (english ? localizedRouteLabel($0) : $0) } ?? ""
            return .init(id: rule.id.uuidString, name: rule.name, detail: detail, status: status + label,
                         enabled: manager.isEnabled(rule.id), device: machine.map(mappingDeviceID),
                         route: rule.routeMode == .automatic ? nil : rule.deviceID.uuidString, session: rule.scope == .session)
        }
        let host = models.host
        let grants = host.portMappings
        let access = RPC.MappingAccess(enabled: host.mappingHosting, status: host.mappingHostingStatus,
            pending: grants.pendingTargets.map { .init(id: rowID("waiting:" + $0.mappingAddress), name: $0.mappingAddress) },
            allowed: grants.allowedTargets.sorted { $0.mappingAddress < $1.mappingAddress }.map {
                .init(id: rowID("granted:" + $0.mappingAddress), name: $0.mappingAddress)
            },
            trusted: grants.trustedRemoteDevices.map { .init(id: $0.id.uuidString, name: $0.name + " · " + $0.lastConnected.formatted()) })
        return .init(persistent: true, devices: devices, rules: rules, editor: editor, access: access, error: manager.storageError)
    }

    private func localizedRouteLabel(_ label: String) -> String {
        for (raw, title) in [("账号", "Account"), ("中继", "Relay"), ("直连优先+中继", "Direct, then relay"), ("直连", "Direct")] where label.hasPrefix(raw + " · ") {
            return title + label.dropFirst(raw.count)
        }
        return label
    }

    func changeMappings(_ operation: RPC.Operation, _ models: DeskModels) throws {
        let viewer = models.viewer
        let manager = viewer.portMappings
        let machines = viewer.portMappingMachineGroups()
        if let id = mappingEdit {
            switch operation {
            case .leaveMapping: mappingEdit = nil; originalMapping = nil; resetFields()
            case .saveMapping(let input):
                guard manager.rules.first(where: { $0.id == id }) == originalMapping, !manager.isEnabled(id),
                      input.form.editing == (originalMapping != nil) else { throw RPC.Failure.stale }
                let form = input.form
                let (machine, record) = try mappingRoute(form.device, form.route, machines)
                let rule = try makeMappingRule(form, id: id, record: record, host: machine.hostDeviceID)
                if input.start && manager.rules.contains(where: { $0.localPort == rule.localPort && manager.isEnabled($0.id) }) {
                    throw RPC.Failure.invalid("local", t("此端口已被另一条映射占用。", "This port is already mapped."))
                }
                try manager.saveRule(rule)
                mappingEdit = nil
                originalMapping = nil
                resetFields()
                if input.start {
                    do { try viewer.startPortMapping(rule) }
                    catch { problem = t("规则已保存，启动失败。", "Saved, but could not start. ") + error.localizedDescription }
                }
            default: throw RPC.Failure.stale
            }
            return
        }
        switch operation {
        case .addMapping:
            guard !machines.isEmpty else { throw RPC.Failure.stale }
            mappingEdit = UUID()
            originalMapping = nil
            resetFields()
        case .changeMapping(let input):
            guard let rule = manager.rules.first(where: { $0.id.uuidString == input.id }) else { throw RPC.Failure.stale }
            let enabled = manager.isEnabled(rule.id)
            switch input.step {
            case .start where !enabled: try viewer.startPortMapping(rule)
            case .stop where enabled: manager.stop(rule.id)
            case .edit where !enabled:
                mappingEdit = rule.id
                originalMapping = rule
                resetFields()
            case .remove: try manager.deleteRule(rule.id)
            default: throw RPC.Failure.stale
            }
        case .switchMapping(let input):
            let (machine, record) = try mappingRoute(input.device, input.route, machines)
            let mode: PortMappingRouteMode = input.route == nil ? .automatic : .pinned
            guard machine.routes.count > 1 else { throw RPC.Failure.stale }
            if let id = input.id {
                guard let rule = manager.rules.first(where: { $0.id.uuidString == id }),
                      viewer.machineGroup(for: rule, in: machines)?.id == machine.id else { throw RPC.Failure.stale }
                try viewer.switchPortMappingRoute(rule, to: record, mode: mode)
            } else {
                try viewer.switchMachinePortMappingsRoute(in: machine, to: record, mode: mode)
            }
        case .mappingPermission(let input): try changeMappingAccess(input, models.host)
        default: throw RPC.Failure.stale
        }
    }

    private func mappingRoute(_ device: String, _ route: String?, _ machines: [RemoteMachineGroup]) throws -> (RemoteMachineGroup, UUID) {
        guard let machine = machines.first(where: { mappingDeviceID($0) == device }) else {
            throw RPC.Failure.invalid("device", t("请重新选择设备。", "Select a current device."))
        }
        guard let route else { return (machine, machine.primaryRecord.id) }
        guard let record = UUID(uuidString: route), machine.contains(recordID: record) else {
            throw RPC.Failure.invalid("route", t("请重新选择这台设备的线路。", "Select a current route for this device."))
        }
        return (machine, record)
    }

    func makeMappingRule(_ form: RPC.MappingForm, id: UUID, record: UUID, host: UUID?) throws -> PortMappingRule {
        func port(_ input: String, _ field: String) throws -> UInt16 {
            guard let value = UInt16(input), value > 0, input.utf8.allSatisfy({ (48...57).contains($0) }) else {
                throw RPC.Failure.invalid(field, t("端口范围为 1 至 65535。", "Enter a port from 1 to 65535."))
            }
            return value
        }
        let local = try port(form.local, "local")
        let remote = try form.port.isEmpty ? local : port(form.port, "port")
        guard let target = try? PortMappingTarget(host: form.host.trimmingCharacters(in: .whitespaces), port: remote) else {
            throw RPC.Failure.invalid("host", t("请输入回环或内网 IP 地址。", "Enter a loopback or private IP address."))
        }
        let name = form.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.utf8.count <= 512, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw RPC.Failure.invalid("name", t("规则名过长或包含控制字符。", "Use a shorter name without control characters."))
        }
        return .init(id: id, deviceID: record, name: name.isEmpty ? target.mappingAddress : name, localPort: local,
                     target: target, scope: form.session ? .session : .independent, hostDeviceID: host,
                     routeMode: form.route == nil ? .automatic : .pinned)
    }

    private func changeMappingAccess(_ input: RPC.MappingPermission, _ host: DeskModel) throws {
        let grants = host.portMappings
        switch input.step {
        case .enable where !host.mappingHosting: host.setMappingHosting(true)
        case .disable where host.mappingHosting: host.setMappingHosting(false)
        case .deny, .review:
            guard let target = grants.pendingTargets.first(where: { rowID("waiting:" + $0.mappingAddress) == input.id }) else { throw RPC.Failure.stale }
            if input.step == .deny { grants.decide(target, allow: false) }
            else { grants.presentPendingRequest(for: target) }
        case .revoke:
            guard let target = grants.allowedTargets.first(where: { rowID("granted:" + $0.mappingAddress) == input.id }) else { throw RPC.Failure.stale }
            grants.revoke(target)
        case .forget:
            guard let device = grants.trustedRemoteDevices.first(where: { $0.id.uuidString == input.id }) else { throw RPC.Failure.stale }
            grants.revokeRemoteDevice(device.id)
        default: throw RPC.Failure.stale
        }
    }
}
