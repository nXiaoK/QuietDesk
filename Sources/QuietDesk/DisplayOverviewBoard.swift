import SwiftUI
import QuietDeskCore

struct DisplayOverviewLayout {
    let frames: [CGRect]
    let bounds: CGRect

    init?(_ displays: [RemoteDisplayInfo]) {
        let frames = displays.compactMap { $0.bounds?.rect }
        guard !frames.isEmpty, frames.count == displays.count,
              frames.indices.allSatisfy({ index in
                  frames[..<index].allSatisfy { other in
                      let overlap = other.intersection(frames[index])
                      return overlap.isNull || overlap.isEmpty
                  }
              }) else { return nil }
        self.frames = frames
        bounds = frames.reduce(CGRect.null) { $0.union($1) }
    }

    func rectangles(in size: CGSize) -> [CGRect] {
        let scale = min(size.width / bounds.width, size.height / bounds.height)
        let offsetX = (size.width - bounds.width * scale) / 2
        let offsetY = (size.height - bounds.height * scale) / 2
        return frames.map {
            CGRect(x: offsetX + ($0.minX - bounds.minX) * scale, y: offsetY + ($0.minY - bounds.minY) * scale,
                   width: $0.width * scale, height: $0.height * scale)
        }
    }
}

struct StitchedDisplayBoard: View {
    let displays: [RemoteDisplayInfo]
    let layout: DisplayOverviewLayout
    let image: (RemoteDisplayInfo) -> CGImage?

    var body: some View {
        GeometryReader { geometry in
            let rects = layout.rectangles(in: geometry.size)
            ForEach(Array(displays.enumerated()), id: \.element.id) { index, display in
                let rect = rects[index]
                DisplayOverviewPicture(display: display, image: image(display))
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
            }
        }
    }
}

struct DisplayOverviewPicture: View {
    let display: RemoteDisplayInfo
    let image: CGImage?

    var body: some View {
        ZStack {
            Color.black
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else {
                Text("未取得画面").font(.caption).foregroundStyle(.white)
            }
        }
        .clipped()
        .overlay(Rectangle().strokeBorder(.white.opacity(0.35)))
        .accessibilityLabel(display.summary)
        .accessibilityValue(image == nil ? "未取得画面" : "低清预览")
    }
}
