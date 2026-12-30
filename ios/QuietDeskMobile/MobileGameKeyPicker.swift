#if os(iOS)
import QuietDeskCore
import SwiftUI

struct MobileGameKeyPicker: View {
    let enabled: Bool
    let canControl: Bool
    let save: (MobileGameKeyProfile) -> Bool
    let toggle: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var saved: MobileGameKeyProfile
    @State private var draft: MobileGameKeyDraft
    @State private var editText: String
    @State private var importing = false
    @State private var discard = false
    @State private var status: String?
    @FocusState private var editing: Bool
    @ScaledMetric(relativeTo: .callout) private var cell: CGFloat = 44.0

    init(profile: MobileGameKeyProfile, enabled: Bool, canControl: Bool,
         save: @escaping (MobileGameKeyProfile) -> Bool, toggle: @escaping () -> Void) {
        self.enabled = enabled
        self.canControl = canControl
        self.save = save
        self.toggle = toggle
        _saved = State(initialValue: profile)
        _draft = State(initialValue: .init(profile: profile))
        _editText = State(initialValue: profile.labels.joined(separator: " "))
    }

    private var modified: Bool { draft.profile != saved }
    private var typed: Bool { editText != draft.profile.labels.joined(separator: " ") }
    private var dirty: Bool { modified || typed }
    private func role(_ index: Int) -> String { QuietDeskText.text(MobileGameKeyDraft.actions[index]) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(QuietDeskText.text("先选动作，再点下方按键。选择已占用的键会交换两个动作。"))
                        .font(.subheadline).foregroundStyle(.secondary)
                    slots
                    Text(status ?? QuietDeskText.format("为“%@”选择按键", role(draft.role)))
                        .font(.subheadline.weight(.semibold)).accessibilityAddTraits(.updatesFrequently)
                    Picker(QuietDeskText.text("按键类型"), selection: $draft.category) {
                        ForEach(MobileGameKeyDraft.Category.allCases, id: \.self) { group in
                            Text(QuietDeskText.text(group.rawValue)).tag(group)
                        }
                    }.pickerStyle(.segmented)
                    palette
                    actions
                    importer
                }
                .padding(16).frame(maxWidth: 560)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(QuietDeskText.text("游戏触屏键位"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(QuietDeskText.text("完成")) { if dirty { discard = true } else { dismiss() } }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(QuietDeskText.text("保存键位"), action: commit)
                        .disabled(!modified || !canControl || typed)
                }
            }
            .interactiveDismissDisabled(dirty)
            .confirmationDialog(QuietDeskText.text("放弃未保存的更改？"), isPresented: $discard, titleVisibility: .visible) {
                Button(QuietDeskText.text("放弃"), role: .destructive) { dismiss() }
                Button(QuietDeskText.text("取消"), role: .cancel) {}
            }
        }
    }

    private var slots: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: cell > 60 ? 2 : 3), spacing: 8) {
            ForEach(draft.profile.labels.indices, id: \.self) { index in
                let selected = draft.role == index
                Button { draft.role = index; status = nil } label: {
                    VStack(spacing: 5) {
                        Text(role(index)).font(.caption.weight(.semibold))
                        Text(MobileGameKeyDraft.display(draft.profile.labels[index])).font(.title3.monospaced().bold())
                    }
                    .frame(maxWidth: .infinity, minHeight: 62).padding(.vertical, 3)
                    .background(fill(selected), in: RoundedRectangle(cornerRadius: 14))
                    .foregroundStyle(selected ? Color.white : .primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(role(index))
                .accessibilityValue(draft.profile.labels[index])
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("action-\(index)")
            }
        }.disabled(typed)
    }

    private var palette: some View {
        VStack(spacing: 6) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: max(44, cell)), spacing: 6)], spacing: 6) {
                ForEach(draft.category.choices, id: \.self) { key($0) }
            }
            key("SPACE")
        }.disabled(typed)
    }

    private func fill(_ selected: Bool) -> Color {
        selected ? .accentColor : Color(uiColor: .secondarySystemGroupedBackground)
    }

    private func key(_ label: String) -> some View {
        let owner = draft.profile.labels.firstIndex(of: label)
        let selected = owner == draft.role
        return Button {
            let previous = draft.assign(label)
            editText = draft.profile.labels.joined(separator: " ")
            if let previous, previous != draft.role {
                status = QuietDeskText.format("%@ 与 %@ 的按键已交换", role(draft.role), role(previous))
            } else {
                status = QuietDeskText.format("%@ 已绑定 %@", role(draft.role), MobileGameKeyDraft.display(label))
            }
        } label: {
            Text(MobileGameKeyDraft.display(label)).font(.body.monospaced().weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: max(44, cell))
                .foregroundStyle(selected ? Color.white : .primary)
                .background(fill(selected), in: RoundedRectangle(cornerRadius: 10))
                .overlay {
                    if owner != nil && !selected {
                        RoundedRectangle(cornerRadius: 10).stroke(Color.accentColor, lineWidth: 1.5)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(owner.map { QuietDeskText.format("用于%@", role($0)) } ?? "")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("key-" + label)
    }

    private var actions: some View {
        VStack(spacing: 10) {
            Button {
                guard !dirty, canControl else { return }
                toggle()
            } label: {
                Text(QuietDeskText.text(enabled ? "暂停游戏键位" : "启用游戏键位"))
                    .frame(maxWidth: .infinity, minHeight: 34)
            }
            .buttonStyle(.borderedProminent).disabled(dirty || !canControl)
            if modified { Text(QuietDeskText.text("保存后即可使用新键位。")).font(.caption).foregroundStyle(.secondary) }
            Button(QuietDeskText.text("恢复默认")) { replace(.defaults) }.disabled(typed)
        }
    }

    private var importer: some View {
        DisclosureGroup(QuietDeskText.text("导入旧键位"), isExpanded: Binding(
            get: { importing }, set: { show in if !typed || show { importing = show } })) {
            VStack(alignment: .leading, spacing: 10) {
                Text(QuietDeskText.text("可用 A–Z、0–9、UP、LEFT、DOWN、RIGHT、SPACE"))
                    .font(.caption).foregroundStyle(.secondary)
                TextField(QuietDeskText.text("六个键，以空格分隔"), text: $editText)
                    .textInputAutocapitalization(.characters).autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder).focused($editing)
                    .onChange(of: editText) { _, value in if value.count > 64 { editText = String(value.prefix(64)) } }
                HStack {
                    Button(QuietDeskText.text("导入")) {
                        if let next = MobileGameKeyProfile(editText) { replace(next) }
                    }.disabled(MobileGameKeyProfile(editText) == nil)
                    Spacer()
                    Button(QuietDeskText.text("取消")) { replace(draft.profile) }
                }.buttonStyle(.bordered)
            }.padding(.top, 8)
        }
        .padding(14).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private func replace(_ profile: MobileGameKeyProfile) {
        draft.profile = profile
        editText = profile.labels.joined(separator: " ")
        importing = false
        editing = false
        status = nil
    }

    private func commit() {
        guard modified, canControl, !typed else { return }
        guard save(draft.profile) else {
            status = QuietDeskText.text("无法保存键位，请重试。")
            return
        }
        saved = draft.profile
        status = QuietDeskText.text("键位已保存")
    }
}
#endif
