#if os(iOS)
import QuietDeskCore
import SwiftUI

struct MobileCommunityPreferences: View {
    let hub: MobileRelayHub
    let apply: (MobileHubCommand.Change, Bool) -> Void
    @State private var question: Review?
    @State private var editing = false

    private struct Review: Identifiable {
        let id = UUID()
        let title, message: String
        let change: MobileHubCommand.Change
    }

    var body: some View {
        CommunityCard(title: "消费与选路", symbol: "point.3.connected.trianglepath.dotted") {
            CommunityNote("优先直连，其次使用自有节点，两者均免费。收藏与优先地区会影响后续选路，节点不可用时会自动换线。")
            Toggle(QuietDeskText.text("允许互助消费"), isOn: Binding(get: { hub.consume }, set: { next in
                guard next != hub.consume else { return }
                question = Review(title: next ? "开启互助消费？" : "关闭互助消费？",
                    message: next ? "直连和自用免费。借用他人节点时分段预留余额，根据双方回执按 1∶1 结算。"
                                  : "正在使用互助节点的连接可能中断，已用流量仍会结算。",
                    change: .consume(next))
            }))
            .accessibilityIdentifier("community.consume")
            .disabled(!hub.consume && (!hub.enabled || !hub.canConsume))
            if !hub.enabled { CommunityNote("当前账号或服务器未开放互助。") }
            else if !hub.canConsume { CommunityNote("当前账号暂不能开启消费。") }
            if let quality = hub.qualityFirst, hub.priorityRevision != nil {
                Divider()
                Toggle(QuietDeskText.text("质量优先"), isOn: Binding(get: { quality }, set: { value in
                    if value != quality { apply(.quality(value), false) }
                })).accessibilityIdentifier("community.priority")
                CommunityNote("在平台与互助线路之间优先选择质量更好的节点。此设置不会开启消费。")
            }
            HStack {
                Text(QuietDeskText.text("优先地区"))
                Spacer(minLength: 8)
                Menu {
                    regionOption("")
                    ForEach(hub.regions, id: \.self) { regionOption($0) }
                } label: {
                    HStack {
                        Text(verbatim: hub.preferences.region.isEmpty ? QuietDeskText.text("自动选择") : hub.preferences.region)
                        Image(systemName: "chevron.up.chevron.down").font(.caption)
                    }.frame(minHeight: 42)
                }.accessibilityIdentifier("community.region")
            }
        }
        CommunityCard(title: "文件与端口映射", symbol: "shield.lefthalf.filled") {
            let prefs = hub.preferences
            Toggle(QuietDeskText.text("仅直连与自有节点"), isOn: Binding(get: { prefs.ownOnly }, set: { value in
                guard value != prefs.ownOnly else { return }
                let change = MobileHubCommand.Change.limit(ownOnly: value, threshold: prefs.threshold.bytes)
                if value { apply(change, false) }
                else {
                    question = Review(title: "允许文件与映射使用计费线路？", message: Self.guardHint, change: change)
                }
            })).accessibilityIdentifier("community.ownOnly")
            CommunityNote(Self.guardHint)
            Button { editing = true } label: {
                HStack {
                    Text(QuietDeskText.text("二次确认阈值"))
                    Spacer()
                    Text(verbatim: prefs.threshold.text).monospacedDigit()
                    Image(systemName: "chevron.right").font(.caption)
                }.frame(minHeight: 44)
            }
            .accessibilityIdentifier("community.threshold")
        }
        .sheet(isPresented: $editing) {
            MobileThresholdEditor(original: hub.preferences.threshold) { value in
                apply(.limit(ownOnly: hub.preferences.ownOnly, threshold: value.bytes), false)
            }
        }
        .alert(QuietDeskText.text(question?.title ?? ""), isPresented: Binding(
            get: { question != nil }, set: { if !$0 { question = nil } }
        ), presenting: question) { choice in
            Button(QuietDeskText.text("确认")) { apply(choice.change, true) }
            Button(QuietDeskText.text("取消"), role: .cancel) {}
        } message: { choice in
            Text(QuietDeskText.text(choice.message))
        }
        .onChange(of: hub) { _, _ in question = nil; editing = false }
    }

    private static let guardHint = "放开限制后，使用互助或平台线路前会显示余额和预估用量。超出阈值或总量未知时需再次确认。"

    private func regionOption(_ value: String) -> some View {
        Button {
            if value != hub.preferences.region { apply(.region(value), false) }
        } label: {
            let text = value.isEmpty ? QuietDeskText.text("自动选择") : value
            if value == hub.preferences.region { Label(text, systemImage: "checkmark") }
            else { Text(verbatim: text) }
        }
    }
}

struct MobileThresholdEditor: View {
    let original: MobileTrafficAmount
    let save: (MobileTrafficAmount) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var input: String
    @State private var unit: MobileTrafficAmount.Unit

    init(original: MobileTrafficAmount, save: @escaping (MobileTrafficAmount) -> Void) {
        self.original = original
        self.save = save
        _unit = State(initialValue: original.editUnit)
        _input = State(initialValue: original.value(in: original.editUnit, places: 6))
    }

    private var amount: MobileTrafficAmount? { .threshold(input, unit: unit) }

    var body: some View {
        NavigationStack {
            Form {
                TextField(QuietDeskText.text("二次确认阈值"), text: $input)
                    .keyboardType(.decimalPad)
                    .accessibilityIdentifier("community.threshold.value")
                Picker(QuietDeskText.text("单位"), selection: $unit) {
                    ForEach(MobileTrafficAmount.Unit.allCases, id: \.self) { unit in
                        Text(verbatim: unit.rawValue).tag(unit)
                    }
                }.pickerStyle(.segmented)
                if amount == nil {
                    Text(QuietDeskText.text("请输入大于 0 且不超过 1,024 GB 的数值，最多 6 位小数。"))
                        .font(.footnote).foregroundStyle(MobilePalette.danger)
                }
            }
            .navigationTitle(QuietDeskText.text("二次确认阈值")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(QuietDeskText.text("取消")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(QuietDeskText.text("保存")) {
                        if let amount { dismiss(); save(amount) }
                    }.disabled(amount == nil || amount == original)
                }
            }
        }.presentationDetents([.medium, .large])
    }
}
#endif
