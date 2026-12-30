import SwiftUI

@MainActor
public struct AccountBookActions: View {
    @ObservedObject private var book: AccountAddressBook
    @State private var showingGroups = false
    private let peers: [AccountPeerState]

    public init(book: AccountAddressBook, peers: [AccountPeerState]) {
        self.book = book
        self.peers = peers
    }

    public var body: some View {
        if book.available {
            HStack {
                Button("管理地址簿") { showingGroups = true }
                Button("同步地址簿") { book.sync() }
                if book.pendingCount > 0 { Text("\(book.pendingCount) 项待处理").foregroundStyle(.secondary) }
            }
            .font(.footnote)
            if let issue = book.issue { Text(issue).font(.footnote).foregroundStyle(.secondary) }
            Color.clear.frame(height: 0)
                .sheet(isPresented: $showingGroups) {
                    NavigationStack { GroupDirectory(book: book, peers: peers) }
                        .frame(idealWidth: 430, idealHeight: 400)
                }
                .onChange(of: book.generation) { _, _ in showingGroups = false }
        }
    }
}

@MainActor
private struct GroupDirectory: View {
    @ObservedObject var book: AccountAddressBook
    let peers: [AccountPeerState]
    @Environment(\.dismiss) private var dismiss
    @State private var newGroup = AccountDeviceReference(.group, UUID())

    var body: some View {
        List {
            ForEach(book.groups, id: \.ref) { group in
                NavigationLink(group.value.name ?? "分组") {
                    AccountBookEditor(book: book, ref: group.ref, title: group.value.name ?? "分组")
                }
            }
            ForEach(book.pendingGroups, id: \.self) { ref in
                NavigationLink(book.draft(ref)?.write.value?.name ?? "待处理分组") {
                    AccountBookEditor(book: book, ref: ref, title: "分组")
                }
            }
            let missing = book.missingDevices(peers)
            if !missing.isEmpty {
                Section("当前不在设备列表") {
                    ForEach(missing, id: \.self) { ref in
                        let name = book.value(ref)?.alias ?? book.draft(ref)?.write.value?.alias
                        let title = name.flatMap { $0.isEmpty ? nil : $0 } ?? String(ref.id.prefix(8))
                        NavigationLink(title) { AccountBookEditor(book: book, ref: ref, title: title) }
                    }
                }
            }
            NavigationLink("新建分组") {
                AccountBookEditor(book: book, ref: newGroup, title: "新建分组")
                    .onDisappear { newGroup = .init(.group, UUID()) }
            }
        }
        .navigationTitle("地址簿")
        .toolbar { Button("完成") { dismiss() } }
    }
}

@MainActor
public struct AccountBookEditor: View {
    @ObservedObject private var book: AccountAddressBook
    @Environment(\.dismiss) private var dismiss
    private let ref: AccountDeviceReference
    private let title: String
    @State private var generation: UUID
    @State private var baseline: AccountBookEntry?
    @State private var fields: AccountBookValue
    @State private var tags: String
    @State private var merging = false

    public init(book: AccountAddressBook, ref: AccountDeviceReference, title: String) {
        self.book = book
        self.ref = ref
        self.title = title
        _generation = State(initialValue: book.generation)
        _baseline = State(initialValue: book.entry(ref))
        let value = book.draft(ref)?.write.value ?? book.value(ref) ?? AccountBookValue()
        _fields = State(initialValue: value)
        _tags = State(initialValue: (value.tags ?? []).joined(separator: "\n"))
    }

    public var body: some View {
        Form {
            if let draft = book.draft(ref) {
                if let conflict = draft.conflict {
                    Section("同步冲突") {
                        LabeledContent("服务器", value: conflict.current.deleted || conflict.current.version == 0
                            ? "无条目" : summary(conflict.current.value))
                        LabeledContent("本机草稿", value: summary(draft.write.value))
                        Button("采用服务器版本") { book.discardDraft(ref, generation: generation); dismiss() }
                        Button("覆盖服务器版本") { save(draft.write.value, against: conflict.current) }
                        if let proposed = draft.write.value {
                            Button("编辑合并结果") {
                                fields = proposed.merging(current: conflict.current.deleted ? nil : conflict.current.value, base: draft.base)
                                tags = (fields.tags ?? []).joined(separator: "\n")
                                merging = true
                            }
                        }
                    }
                    if merging {
                        editorFields
                        Button("提交合并结果") { save(editedValue, against: conflict.current) }
                            .disabled(!valid)
                    }
                } else {
                    Section {
                        LabeledContent("待同步", value: summary(draft.write.value))
                        Button("重试同步") { book.sync() }
                        Button("丢弃本机草稿", role: .destructive) {
                            book.discardDraft(ref, generation: generation)
                            dismiss()
                        }
                    }
                }
            } else {
                editorFields
                Button("保存") { save(editedValue, against: baseline) }.disabled(!valid)
                if let baseline, !baseline.deleted {
                    Button("移除地址簿资料", role: .destructive) { save(nil, against: baseline) }
                }
            }
            if let issue = book.issue { Text(issue).foregroundStyle(.secondary) }
        }
        .formStyle(.grouped)
        .navigationTitle(title)
        .toolbar { Button("关闭") { dismiss() } }
        .onChange(of: book.generation) { _, _ in dismiss() }
        .frame(idealWidth: 430, idealHeight: 440)
    }

    @ViewBuilder private var editorFields: some View {
        if ref.kind == .group {
            TextField("分组名称", text: text(\.name))
        } else {
            TextField("备注名称", text: text(\.alias))
            Picker("分组", selection: text(\.groupID)) {
                Text("未分组").tag("")
                ForEach(book.groups, id: \.ref) { group in
                    Text(group.value.name ?? "分组").tag(group.ref.id)
                }
                if let group = fields.groupID, !group.isEmpty, !book.groups.contains(where: { $0.ref.id == group }) {
                    Text("未分组（原分组已删除）").tag(group)
                }
            }
            VStack(alignment: .leading) {
                Text("标签（每行一个）").font(.subheadline)
                TextEditor(text: $tags).frame(minHeight: 70).accessibilityLabel("标签")
            }
            Toggle("置顶", isOn: Binding(get: { fields.pinned ?? false }, set: { fields.pinned = $0 }))
        }
    }

    private func text(_ key: WritableKeyPath<AccountBookValue, String?>) -> Binding<String> {
        Binding(get: { fields[keyPath: key] ?? "" }, set: { fields[keyPath: key] = $0 })
    }

    private var editedValue: AccountBookValue {
        var value = fields
        value.name = value.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        value.alias = value.alias?.trimmingCharacters(in: .whitespacesAndNewlines)
        value.tags = ref.kind == .group ? nil : tags.split(separator: "\n").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        return value
    }

    private var valid: Bool {
        let value = editedValue
        let tags = value.tags ?? []
        let strings = tags + [value.name, value.alias].compactMap { $0 }
        return (ref.kind != .group || value.name?.isEmpty == false) && tags.count <= 16 &&
            Set(tags).count == tags.count && strings.allSatisfy {
                $0.unicodeScalars.count <= 64 && $0.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
            }
    }

    private func save(_ value: AccountBookValue?, against base: AccountBookEntry?) {
        book.stage(ref, value: value, baseVersion: base?.version ?? 0,
                   base: base?.deleted == false ? base?.value : nil, generation: generation)
        dismiss()
    }

    private func summary(_ value: AccountBookValue?) -> String {
        guard let value else { return "移除条目" }
        let name = value.name ?? value.alias
        let group = book.groups.first { $0.ref.id == value.groupID }?.value.name
        let parts = [name, group, value.pinned == true ? "置顶" : nil].compactMap { $0 }.filter { !$0.isEmpty }
            + (value.tags ?? [])
        return parts.isEmpty ? "空资料" : parts.joined(separator: " · ")
    }
}

public struct AccountBookDeviceMenu: View {
    let peer: AccountPeerState
    let edit: (AccountDeviceReference) -> Void

    public init(peer: AccountPeerState, edit: @escaping (AccountDeviceReference) -> Void) {
        self.peer = peer
        self.edit = edit
    }

    public var body: some View {
        Menu {
            Button("编辑设备资料") { edit(peer.bookReference) }
        } label: {
            Image(systemName: "ellipsis.circle")
                #if os(iOS)
                .frame(width: 44, height: 44)
                #endif
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        #endif
        .accessibilityLabel("\(peer.name)的地址簿操作")
    }
}
