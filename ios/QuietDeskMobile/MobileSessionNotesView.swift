#if os(iOS)
import QuietDeskCore
import SwiftUI

struct MobileSessionNotesView: View {
    @ObservedObject var account: MobileAccountManager
    let scope: AccountSessionNotes

    @Environment(\.scenePhase) private var scenePhase
    @State private var notes: [AccountSessionNotes.Note]?
    @State private var opened: String?
    @State private var draft: Draft?
    @State private var status: String?
    @State private var operation: Task<Void, Never>?
    @State private var loading = false

    private struct Draft {
        let session: String
        var text = ""
        var submitted: String?
    }

    private var currentScope: Bool { AccountSessionNotes(account.snapshot) == scope }
    private var online: Bool { currentScope && account.snapshot?.server.reachable == true }
    private var active: Bool { online && scenePhase == .active }
    private var actionInProgress: Bool { operation != nil || loading }

    var body: some View {
        List {
            if !currentScope {
                Text("当前账号或设备的会后留言已不可用。")
            } else if !online {
                Text("账号服务暂不可用，恢复连接后会刷新留言。")
            } else if scenePhase == .active {
                Section {
                    if let notes {
                        if notes.isEmpty { Text("暂无会后留言").foregroundStyle(.secondary) }
                        ForEach(notes) { note in row(note) }
                    } else if status == nil {
                        ProgressView("正在检查留言…")
                    }
                    if let status { Text(status).foregroundStyle(.secondary) }
                    if operation != nil { ProgressView() }
                } footer: {
                    Text("仅限对方单独授权且成功结束的设备 ID 会话。留言投递至指定设备，授权和留言最多保留 7 天。")
                }
                .disabled(operation != nil)
            }
        }
        .navigationTitle("会后留言")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if active {
                Button("刷新", systemImage: "arrow.clockwise") { perform(.list) }
                    .disabled(actionInProgress)
            }
        }
        .task(id: active) {
            guard active else { return }
            while !Task.isCancelled {
                if operation == nil { await reload() }
                do { try await Task.sleep(for: .seconds(10)) }
                catch { return }
            }
        }
        .onChange(of: active) { _, isActive in
            if !isActive { clearVisibleNotes() }
        }
        .onChange(of: currentScope) { _, isCurrent in
            if !isCurrent { draft = nil }
        }
        .onDisappear {
            clearVisibleNotes()
            draft = nil
        }
    }

    @ViewBuilder
    private func row(_ note: AccountSessionNotes.Note) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(note.incoming ? "来自" : "发往").font(.caption).foregroundStyle(.secondary)
            Text(verbatim: "\(note.deviceName) · \(note.deviceNid)").font(.headline)
            if (!note.incoming || opened == note.id), let body = note.body {
                Text(verbatim: body).textSelection(.enabled)
            }
            switch note.state {
            case "allowed":
                if !note.incoming {
                    if draft?.session == note.id {
                        compose(note)
                    } else {
                        Button("写留言") { draft = Draft(session: note.id) }
                    }
                }
                Button("撤销授权", role: .destructive) { perform(.cancel, session: note.id) }.disabled(loading)
            case "pending":
                if note.incoming {
                    Button("打开留言") { perform(.open, session: note.id) }.disabled(loading)
                } else {
                    Text("等待对方打开").foregroundStyle(.secondary)
                }
                Button("取消留言", role: .destructive) { perform(.cancel, session: note.id) }.disabled(loading)
            case "delivered":
                if note.incoming, opened != note.id {
                    Button("查看留言") { perform(.open, session: note.id) }.disabled(loading)
                } else {
                    Text("已接收").foregroundStyle(.secondary)
                }
                Button("删除双方服务器记录", role: .destructive) { perform(.delete, session: note.id) }.disabled(loading)
            default:
                EmptyView()
            }
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("sessionNote-\(note.deviceNid)")
    }

    private func compose(_ note: AccountSessionNotes.Note) -> some View {
        let text = draft?.text ?? ""
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 8) {
            TextField("留言内容", text: Binding(get: { draft?.text ?? "" }, set: { draft?.text = $0 }),
                      axis: .vertical)
                .lineLimit(2...5)
                .disabled(draft?.submitted != nil)
            if body.utf8.count > 2048 { Text("留言超过 2048 字节。").font(.footnote) }
            Button(draft?.submitted == nil ? "投递至此设备" : "重试投递") {
                perform(.send, session: note.id, body: draft?.submitted ?? body)
            }
            .disabled(loading || body.isEmpty || body.utf8.count > 2048)
            Button("放弃草稿") { draft = nil }
        }
    }

    private func clearVisibleNotes() {
        operation?.cancel()
        notes = nil
        opened = nil
        status = nil
    }

    private func call(_ action: AccountSessionNotes.Action, session: String? = nil,
                      body: String? = nil) async throws -> [AccountSessionNotes.Note] {
        guard active else { throw CancellationError() }
        let reply = try await scope.call(account, action: action, session: session, body: body)
        guard active else { throw CancellationError() }
        return reply
    }

    private func reload() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let list = try await call(.list)
            notes = list
            if let draft, !list.contains(where: { $0.id == draft.session && $0.state == "allowed" }) {
                self.draft = nil
            }
            if let opened, !list.contains(where: { $0.id == opened && $0.state == "delivered" }) {
                self.opened = nil
            }
            status = nil
        } catch is CancellationError {
        } catch {
            guard active, !Task.isCancelled else { return }
            notes = nil
            opened = nil
            status = error.localizedDescription
        }
    }

    private func perform(_ action: AccountSessionNotes.Action, session: String? = nil, body: String? = nil) {
        guard active, !actionInProgress else { return }
        if action == .send { draft?.submitted = body }
        operation = Task {
            defer { operation = nil }
            if action == .list {
                await reload()
                return
            }
            do {
                let result = try await call(action, session: session, body: body)
                if action == .open, let note = result.first, note.id == session,
                   let index = notes?.firstIndex(where: { $0.id == note.id }) {
                    opened = note.id
                    notes?[index] = note
                    status = nil
                } else {
                    if action == .send { draft = nil }
                    if action == .cancel || action == .delete { notes?.removeAll { $0.id == session } }
                    await reload()
                }
            } catch is CancellationError {
            } catch {
                let failure = error.localizedDescription
                await reload()
                if active && !Task.isCancelled { status = failure }
            }
        }
    }
}
#endif
