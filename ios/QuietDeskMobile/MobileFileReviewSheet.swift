#if os(iOS)
import QuietDeskCore
import SwiftUI

struct MobileFileReviewSheet: View {
    @ObservedObject var session: MobileViewerSession

    var body: some View {
        Group {
            if let review = session.fileReview {
                MobileFileReviewContent(review: review, cancel: { session.cancelFileReview() },
                                        approve: session.confirmFileReview)
            }
        }
        .interactiveDismissDisabled()
        .presentationDetents([.medium, .large])
    }
}

struct MobileFileReviewContent: View {
    let review: MobileFileReview
    let cancel: () -> Void
    let approve: (UUID) -> Void

    private var title: String {
        if review.second { return QuietDeskText.text("确认大流量使用") }
        return QuietDeskText.text(review.action.offer == nil ? "发送文件将使用中继" : "接收文件将使用中继")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Label {
                        Text(verbatim: ListFormatter.localizedString(byJoining: review.action.names))
                            .font(.headline).lineLimit(3)
                    } icon: {
                        Image(systemName: review.action.offer == nil ? "arrow.up.doc" : "arrow.down.doc")
                    }
                    if review.checking {
                        ProgressView(QuietDeskText.text("正在核对本次流量…")).frame(minHeight: 52)
                    } else if let quote = review.quote {
                        LabeledContent(QuietDeskText.text("文件总大小"), value: MobileTrafficAmount(quote.bytes).text)
                        LabeledContent(QuietDeskText.text("计费方式"),
                                       value: QuietDeskText.text(quote.platform ? "平台日配额" : "互助流量 1∶1"))
                        LabeledContent(QuietDeskText.text(quote.platform ? "配额剩余 / 每日上限" : "当前可用余额"),
                                       value: quote.available)
                        if quote.requiresSecond {
                            Label(QuietDeskText.format("文件总量超过 %@，需要再次确认。", MobileTrafficAmount(quote.threshold).text),
                                  systemImage: "exclamationmark.triangle.fill")
                                .font(.callout).foregroundStyle(.orange)
                        }
                        Text(QuietDeskText.text("预估用量按文件大小计算，实际按中继转发量结算，包含传输开销。"))
                            .font(.footnote).foregroundStyle(.secondary)
                        Button(role: review.second ? .destructive : nil) { approve(review.decision) } label: {
                            Text(QuietDeskText.text(!review.second && quote.requiresSecond ? "继续" :
                                review.action.offer == nil ? "确认发送" : "接收并保存"))
                                .frame(maxWidth: .infinity, minHeight: 34)
                        }.buttonStyle(.borderedProminent).id(review.decision)
                    }
                }.frame(maxWidth: 480).padding(20)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(QuietDeskText.text("取消"), action: cancel)
                }
            }
        }
    }
}
#endif
