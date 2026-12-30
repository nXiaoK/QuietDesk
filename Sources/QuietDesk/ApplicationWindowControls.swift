import AppKit
import QuietDeskCore
import SwiftUI

/// One compact source switcher in the device group of the shared toolbar.
/// A late focus notification cannot label the newly selected app as paused.
struct ApplicationWindowControls: View {
    let selection: RemoteApplicationSelection
    let busy: Bool
    let mayControl: Bool
    let canSwitch: Bool
    let switchApplication: () -> Void
    @State private var pausedEpoch: UUID?

    private var unfocusedEpoch: UUID? {
        !busy && mayControl && !selection.focused ? selection.epoch : nil
    }

    var body: some View {
        Button(action: switchApplication) {
            HStack(spacing: 5) {
                if busy {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(QuietDeskText.text("正在切换画面…"))
                } else if let unfocusedEpoch, pausedEpoch == unfocusedEpoch {
                    Image(systemName: "pause.circle.fill").foregroundStyle(DeskPalette.amber)
                        .accessibilityLabel(QuietDeskText.text("等待应用回到前台"))
                } else {
                    Image(systemName: mayControl ? "square.grid.2x2" : "eye")
                }
                Text(verbatim: selection.name).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 11.5, weight: .medium))
            .frame(minWidth: 42, maxWidth: 140, minHeight: 26)
            .padding(.horizontal, 4)
            .foregroundStyle(DeskPalette.accent)
            .background(DeskPalette.selection, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("application.switch")
        .accessibilityLabel(QuietDeskText.text("切换应用"))
        .help(QuietDeskText.text(selection.focused ? "切换远程应用或窗口…" : "应用已失去焦点，请重新选择"))
        .disabled(!canSwitch || busy)
        .task(id: unfocusedEpoch) {
            pausedEpoch = nil
            guard let unfocusedEpoch else { return }
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            pausedEpoch = unfocusedEpoch
        }
    }
}
