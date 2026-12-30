import Foundation

extension RPC.Failure: LocalizedError {
    var errorDescription: String? { message }

    static var stale: Self { .init(code: "stale") }
    static func invalid(_ field: String, _ message: String) -> Self {
        .init(code: "invalid", field: field, message: message)
    }
}

extension WorkspacePanels {
    func document(_ models: DeskModels, _ updates: UpdateController) -> RPC.Document? {
        let content: RPC.Content
        switch page {
        case nil, "newConnection", "byId": content = .launcher(launcher(models))
        case "mappings": content = .mappings(mappingState(models))
        case "history": content = .history(diagnostics(models.viewer))
        case "benchmark": content = .benchmark(benchmarkState(models.viewer, models.arrangedConnections))
        case "assistance":
            guard let assistance else { return nil }
            content = .assistance(assistance.state(self))
        case "account": content = .account(accountState(models))
        case "wall":
            guard let directory else { return nil }
            content = .wall(directory.state(models, self))
        case "proxy": content = .proxy(proxyState())
        case "files": content = .files(fileCenter(models))
        case "relay": content = .relay(relayState(models.viewer))
        case "lines": content = .lines(trafficState(models.services.account))
        case "sharing": content = .sharing(sharingState(models))
        case "access": content = .access(accessState(models.services.account))
        case "permissions": content = .permissions(permissionState(models))
        case "quality": content = .quality(qualityState(models.host))
        case "identity": content = .identity(identity(models.services.account))
        case "devices": content = .devices(.init(card: deviceCard(models)))
        case "settings": content = .settings(preferences(models))
        case "updates" where updates.enabled: content = .updates(updateState(updates))
        default: return nil
        }
        return RPC.Document(scope: token, content: content, message: message, warning: problem)
    }

    func execute(_ action: WorkspaceRequest.Action, _ models: DeskModels, _ updates: UpdateController) -> RPC.Failure? {
        guard action.scope == token, let operation = action.operation else { return .stale }
        message = nil
        problem = nil
        do {
            switch page {
            case nil, "newConnection", "byId": try launch(operation, models)
            case "mappings": try changeMappings(operation, models)
            case "history": try changeDiagnostics(operation, models.viewer)
            case "benchmark":
                try changeBenchmark(operation, models.viewer) { candidate, record in
                    models.connectUsingBenchmarkCandidate(candidate, record: record) != nil
                }
            case "assistance":
                guard let assistance else { throw RPC.Failure.stale }
                try assistance.apply(operation, self)
            case "account": try changeAccount(operation, models)
            case "wall":
                guard let directory else { throw RPC.Failure.stale }
                try directory.apply(operation, models, self)
            case "proxy": try changeProxy(operation)
            case "files": try applyFileCommand(operation, models)
            case "relay": try changeRelay(operation, models)
            case "lines": try changeTraffic(operation, models.services.account)
            case "sharing": try changeSharing(operation, models)
            case "access":
                guard case .changeAccess(let input) = operation else { throw RPC.Failure.stale }
                try changeAccess(input, models)
            case "permissions":
                guard case .checkPermission(let input) = operation else { throw RPC.Failure.stale }
                try handlePermission(input.action, models)
            case "quality": try changeQuality(operation, models.host)
            case "identity": try changeIdentity(operation, models.services.account)
            case "devices": try changeDevice(operation, models)
            case "settings": try changePreferences(operation, models)
            case "updates" where updates.enabled: try changeUpdates(operation, updates)
            default: throw RPC.Failure.stale
            }
            return nil
        } catch let failure as RPC.Failure { return failure }
        catch { return .init(code: "failed", message: error.localizedDescription) }
    }
}
