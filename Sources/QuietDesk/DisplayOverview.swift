import SwiftUI
import QuietDeskCore

struct DisplayOverview: View {
    @ObservedObject var models: DeskModels
    @ObservedObject var source: DeskModel
    @Binding var stitched: Bool
    let close: () -> Void

    @State private var previews: [UInt32: Preview] = [:]

    private struct Preview {
        let stream: MediaStreamID
        let image: CGImage
    }

    var body: some View {
        let displays = source.remoteDisplays
        let layout = stitched ? DisplayOverviewLayout(displays) : nil
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("远端显示器").font(.headline)
                Spacer()
                Picker("观看方式", selection: $stitched) {
                    Text("缩略图").tag(false)
                    Text("拼接").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Button("返回会话", action: close).keyboardShortcut(.cancelAction)
            }
            Text(overviewStatus(usingFallback: stitched && layout == nil))
                .font(.callout)
                .foregroundStyle(.secondary)
            if let layout {
                StitchedDisplayBoard(displays: displays, layout: layout, image: previewImage)
                .frame(height: 260)
            }
            if displays.isEmpty {
                ContentUnavailableView("未取得画面", systemImage: "display")
            } else {
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 2), spacing: 12) {
                        ForEach(displays) { display in
                            VStack(alignment: .leading, spacing: 6) {
                                if layout == nil { DisplayOverviewPicture(display: display, image: previewImage(display)).frame(height: 130) }
                                Text(display.summary).font(.callout).lineLimit(1).help(display.summary)
                                if layout != nil, previewImage(display) == nil {
                                    Text("未取得画面").font(.caption).foregroundStyle(.secondary)
                                }
                                HStack {
                                    Button("切换") {
                                        close()
                                        source.selectRemoteDisplay(display.id)
                                    }
                                    .disabled(!source.canSelectRemoteDisplay(display.id))
                                    Button("仅观看分窗") {
                                        models.openDisplayWindow(display.id, beside: source, viewOnly: true)
                                    }
                                    .disabled(!source.supportsDisplayWindows || source.displayWindowLaunch == nil || !canOpen(display))
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(maxHeight: layout == nil ? 450 : 145)
            }
        }
        .padding(20)
        .frame(width: 640)
        .task {
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .milliseconds(500)) } catch { break }
            }
        }
    }

    private func overviewStatus(usingFallback: Bool) -> String {
        if #unavailable(macOS 14.4) { return "当前 macOS 无法确认已呈现画面。仍可切换或分窗观看。" }
        if usingFallback { return "远端布局不可用，已改用缩略图排列。" }
        return "仅观看 · 低清预览来自已打开的会话窗口"
    }

    private func canOpen(_ display: RemoteDisplayInfo) -> Bool {
        source.connected && !source.displaySwitchWorking && source.remoteSelectedDisplayID != display.id
            && models.displayAvailable(display.id, beside: source)
    }

    private func previewImage(_ display: RemoteDisplayInfo) -> CGImage? {
        guard let preview = previews[display.id],
              models.displayPreviewFrame(for: display, beside: source)?.stream == preview.stream else { return nil }
        return preview.image
    }

    private func refresh() async {
        let ready = source.remoteDisplays.compactMap { display in
            models.displayPreviewFrame(for: display, beside: source).map {
                (display.id, $0.stream, RemoteFrameSnapshot(frame: $0.frame))
            }
        }
        let images = await Task.detached(priority: .utility) {
            ready.compactMap { id, stream, snapshot in
                snapshot.previewImage().map { (id, Preview(stream: stream, image: $0)) }
            }
        }.value
        if !Task.isCancelled { previews = Dictionary(uniqueKeysWithValues: images) }
    }
}
