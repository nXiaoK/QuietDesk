import SwiftUI

struct MacSessionPDFPrintControls: View {
    @ObservedObject var printer: MacSessionPDFPrint
    let sessionWindow: () -> NSWindow?
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let status = printer.status {
                Label(status, systemImage: "printer")
            } else {
                LabeledContent("PDF 打印", value: printer.permitted ? "等待被控端选择文件" : "当前会话不可用")
            }
            if let offer = printer.offer {
                Text(offer.names.first ?? "")
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(ByteCountFormatter.string(fromByteCount: Int64(offer.bytes), countStyle: .file))
            }
            HStack {
                if printer.offer != nil { Button("接收 PDF") { printer.accept() } }
                if printer.readyName != nil { Button("打开系统打印面板…") { printer.openPanel(on: sessionWindow()) } }
                if printer.active {
                    Button(printer.offer == nil ? "取消 PDF 任务" : "拒收", role: .destructive) { printer.cancel() }
                }
            }
        }
    }
}
