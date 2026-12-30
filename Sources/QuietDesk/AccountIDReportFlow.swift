import QuietDeskCore
import SwiftUI

@MainActor
struct AccountIDReportFlow: View {
    enum Stage: Equatable {
        case choose, confirm(AccountIDReportReason), submitted

        var confirmation: AccountIDReportReason? {
            if case .confirm(let reason) = self { return reason }
            return nil
        }
    }

    let subject: String
    let cancel: () -> Void
    var permitsSubmission: () -> Bool = { true }
    let submit: (AccountIDReportReason) async throws -> Void
    @State private var reason: AccountIDReportReason?
    @State private var stage = Stage.choose
    @State private var failure: String?
    @State private var request: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("举报来访设备").font(.headline).accessibilityAddTraits(.isHeader)
            switch stage {
            case .choose:
                Text(subject).foregroundStyle(DeskPalette.secondary).lineLimit(2)
                Picker("举报原因", selection: $reason) {
                    Text("请选择").tag(nil as AccountIDReportReason?)
                    ForEach(AccountIDReportReason.allCases, id: \.self) { value in
                        Text(value.title).tag(Optional(value))
                    }
                }
                HStack {
                    Spacer()
                    Button("返回", action: cancel).buttonStyle(DeskButtonStyle(.secondary))
                        .keyboardShortcut(.cancelAction)
                    Button("继续") {
                        if let reason { stage = .confirm(reason) }
                    }
                    .buttonStyle(DeskButtonStyle(.primary))
                    .disabled(reason == nil)
                }
            case .confirm(let reason):
                Text("将以「\(reason.title)」为原因，把这次来访提交给账号服务审核。")
                    .fixedSize(horizontal: false, vertical: true)
                if let failure {
                    Text(failure).font(.caption).foregroundStyle(DeskPalette.amber)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button("上一步") { failure = nil; stage = .choose }
                        .buttonStyle(DeskButtonStyle(.secondary)).disabled(request != nil)
                        .keyboardShortcut(.cancelAction)
                    Button(request == nil ? "确认举报" : "正在提交…", role: .destructive, action: send)
                        .buttonStyle(DeskButtonStyle(.secondary)).disabled(request != nil)
                }
            case .submitted:
                Text("举报已提交。").foregroundStyle(DeskPalette.secondary)
                HStack {
                    Spacer()
                    Button("返回", action: cancel).buttonStyle(DeskButtonStyle(.secondary))
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .onDisappear { request?.cancel() }
    }

    private func send() {
        guard let reason = stage.confirmation, request == nil, permitsSubmission() else { return }
        failure = nil
        request = Task {
            defer { request = nil }
            do {
                try await submit(reason)
                try Task.checkCancellation()
                stage = .submitted
            } catch is CancellationError {
                return
            } catch {
                failure = accountIDActionMessage(error, fallback: "举报暂未提交，请重试")
            }
        }
    }
}

func accountIDActionMessage(_ error: any Error, fallback: String) -> String {
    (error as? AccountKernelError)?.message ?? fallback
}
