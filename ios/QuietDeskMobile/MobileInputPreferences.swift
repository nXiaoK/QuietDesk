#if os(iOS)
import QuietDeskCore
import SwiftUI
import UIKit

/// Defaults are copied into a new viewer once. Temporary changes in a session stay local to that viewer.
struct MobileInputPreferences: Equatable {
    private static let key = "session.inputPreferences"
    var trackpad = false
    var virtualMouse = true
    var pointerButtons = true

    static func read(_ defaults: UserDefaults = .standard) -> Self {
        let values = defaults.dictionary(forKey: key)
        return Self(trackpad: values?["trackpad"] as? Bool ?? false,
                    virtualMouse: values?["virtualMouse"] as? Bool ?? true,
                    pointerButtons: values?["pointerButtons"] as? Bool ?? true)
    }

    func store(_ defaults: UserDefaults) {
        defaults.set(["trackpad": trackpad, "virtualMouse": virtualMouse, "pointerButtons": pointerButtons], forKey: Self.key)
    }
}

struct MobilePreferencesPage: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    let defaults: UserDefaults
    @State private var input: MobileInputPreferences

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        _input = State(initialValue: .read(defaults))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(QuietDeskText.text("默认输入方式"), selection: $input.trackpad) {
                        Text(QuietDeskText.text("屏幕触控")).tag(false)
                        Text(QuietDeskText.text("鼠标指针")).tag(true)
                    }
                    Toggle(QuietDeskText.text("触控时显示虚拟鼠标"), isOn: $input.virtualMouse)
                    Toggle(QuietDeskText.text("指针模式显示鼠标按键"), isOn: $input.pointerButtons)
                    Button(QuietDeskText.text("恢复默认")) { input = .init() }
                        .disabled(input == .init())
                } header: {
                    Text(QuietDeskText.text("输入与键鼠"))
                } footer: {
                    Text(QuietDeskText.text("用于下次远控。在会话中临时调整不会更改这里的偏好。"))
                }
                Section {
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    } label: {
                        Label(QuietDeskText.text("在系统设置中更改语言"), systemImage: "globe")
                    }
                }
            }
            .navigationTitle(QuietDeskText.text("偏好设置"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(QuietDeskText.text("完成")) { dismiss() }
                }
            }
            .onChange(of: input) { _, value in value.store(defaults) }
        }
    }
}
#endif
