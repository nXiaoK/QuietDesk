import AppKit
import SecurityInterface
import SwiftUI

@MainActor
final class SigningCertificateGuide: ObservableObject {
    private static let reviewedKey = "reviewedCodeSigningCertificateSHA256"
    private var checkedThisLaunch = false
    private weak var sheet: NSWindow?
    private(set) var busy = false
    @Published private(set) var status = SigningCertificate.Status.unavailable
    @Published private(set) var checking = false
    @Published private(set) var reviewed = false
    @Published private(set) var sessionBlocked = false

    static func shouldCheck(automatic: Bool, background: Bool, checked: Bool, reviewedFingerprint: String?) -> Bool {
        !automatic || (!background && !checked && reviewedFingerprint != SigningCertificate.fingerprint)
    }

    static func shouldPresent(_ status: SigningCertificate.Status, automatic: Bool) -> Bool {
        !automatic || status == .needsReview
    }

    func present(on parent: NSWindow, automatic: Bool, background: Bool, english: Bool,
                 foreground: @escaping () -> Bool, sessionActive: @escaping () -> Bool) {
        guard !busy, Self.shouldCheck(automatic: automatic, background: background, checked: checkedThisLaunch,
                                      reviewedFingerprint: UserDefaults.standard.string(forKey: Self.reviewedKey)),
              !automatic || (foreground() && !sessionActive()) else { return }
        busy = true
        Task { [weak parent] in
            let inspection = await Task.detached(priority: .userInitiated) { SigningCertificate.inspect() }.value
            guard let parent, parent.attachedSheet == nil, NSApp.modalWindow == nil,
                  !automatic || (foreground() && !sessionActive()) else { busy = false; return }
            checkedThisLaunch = true
            if automatic && inspection.status == .trusted {
                UserDefaults.standard.set(SigningCertificate.fingerprint, forKey: Self.reviewedKey)
            }
            guard Self.shouldPresent(inspection.status, automatic: automatic) else { busy = false; return }
            status = inspection.status
            reviewed = false
            sessionBlocked = sessionActive()
            let view = SigningCertificateView(guide: self, english: english, sessionActive: sessionActive)
            let panel = NSWindow(contentViewController: NSHostingController(rootView: view))
            panel.isRestorable = false
            panel.title = english ? "QuietDesk signing certificate" : "QuietDesk 签名证书"
            sheet = panel
            parent.beginSheet(panel) { [weak self] _ in
                self?.busy = false
                self?.sheet = nil
            }
        }
    }

    func close() {
        guard !checking, let sheet, let parent = sheet.sheetParent else { return }
        // Remember the user's choice to finish or skip, never a simulated trust result.
        if !sessionBlocked && (status == .needsReview || status == .trusted) {
            UserDefaults.standard.set(SigningCertificate.fingerprint, forKey: Self.reviewedKey)
        }
        parent.endSheet(sheet)
    }

    func inspectTrust(english: Bool, sessionActive: @escaping () -> Bool) {
        guard !checking, status == .needsReview, let sheet else { return }
        checking = true
        Task {
            defer { checking = false }
            // Revalidate the running app immediately before offering the system UI.
            let inspection = await Task.detached(priority: .userInitiated) { SigningCertificate.inspect() }.value
            status = inspection.status
            sessionBlocked = sessionActive()
            guard self.sheet === sheet, sheet.sheetParent != nil, !sessionBlocked, status == .needsReview else { return }
            guard let trust = inspection.makePanelTrust(),
                  let panel: SFCertificateTrustPanel = SFCertificateTrustPanel.shared() else {
                status = .unavailable
                return
            }
            let message = english
                ? "Review the QuietDesk certificate. If you choose to trust it, change only Code Signing under Trust."
                : "核对 QuietDesk 证书。如果决定信任，请展开「信任」，仅调整「代码签名」。"
            // The system owns consent and authorization. Its return code does not indicate durable trust.
            _ = panel.runModal(for: trust, message: message)
            status = await Task.detached(priority: .userInitiated) { SigningCertificate.inspect().status }.value
            sessionBlocked = sessionActive()
            reviewed = true
        }
    }
}

private struct SigningCertificateView: View {
    @ObservedObject var guide: SigningCertificateGuide
    let english: Bool
    let sessionActive: () -> Bool

    private func t(_ zh: String, _ en: String) -> String { english ? en : zh }

    private var title: String {
        switch guide.status {
        case .trusted: return t("代码签名已受信任", "Code signing is trusted")
        case .denied: return t("系统已拒绝信任", "Trust was denied")
        case .unavailable: return t("无法验证签名证书", "Could not verify the certificate")
        case .notApplicable: return t("此版本无需自签证书向导", "This build doesn’t use the certificate guide")
        case .needsReview:
            return guide.reviewed ? t("证书仍未受信任", "The certificate is still untrusted")
                : t("检查 QuietDesk 签名证书", "Review the QuietDesk certificate")
        }
    }

    private var explanation: String {
        switch guide.status {
        case .trusted:
            return t("macOS 已信任此证书用于代码签名。屏幕录制和辅助功能仍需单独授权。",
                     "macOS trusts this certificate for code signing. Screen Recording and Accessibility are separate permissions.")
        case .denied:
            return t("请保留现有信任设置。如有疑问，请联系这台 Mac 的管理员。",
                     "Leave the current trust settings in place. Contact your Mac administrator if you need help.")
        case .unavailable:
            return t("请核对安装包来源、应用签名和证书有效期。向导无法为此版本提供信任操作。",
                     "Check the download source, app signature and certificate dates. Trust options are unavailable.")
        case .notApplicable:
            return t("向导仅适用于使用项目指定自签证书的正式安装包。",
                     "The guide is only available for releases signed with the project’s self-signed certificate.")
        case .needsReview:
            if guide.sessionBlocked {
                return t("远程会话期间无法调整信任。结束会话后，请从菜单栏重新打开「签名证书」。",
                         "Trust options are unavailable during a remote session. Reopen Signing Certificate from the menu bar after disconnecting.")
            }
            return t("此版本使用自签证书，未经 Apple 公证。信任后，macOS 也会信任用这张证书签名的其他软件。你可以跳过，稍后从菜单栏的「签名证书」重新查看。",
                     "This build is self-signed and hasn’t been notarized by Apple. Trust also applies to other software signed by this certificate. You can skip this and reopen Signing Certificate from the menu bar.")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: guide.status == .trusted ? "checkmark.shield.fill" : "shield")
                    .font(.title).foregroundStyle(guide.status == .trusted ? Color.green : Color.accentColor)
                Text(title).font(.title2.bold())
            }
            Text(explanation).fixedSize(horizontal: false, vertical: true)
            if guide.status == .needsReview || guide.status == .trusted {
                VStack(alignment: .leading, spacing: 6) {
                    Text("QuietDesk Self-Signed Code Signing").fontWeight(.medium)
                    Text(t("证书指纹（SHA-256）", "Certificate fingerprint (SHA-256)")).foregroundStyle(.secondary)
                    let pin = SigningCertificate.fingerprint.uppercased()
                    Text(verbatim: String(pin.prefix(32)) + "\n" + String(pin.suffix(32)))
                        .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            }
            let canReview = guide.status == .needsReview && !guide.sessionBlocked
            if canReview {
                Text(t("请在系统面板中核对指纹。如需信任，仅调整「代码签名」。这不会授予录屏或辅助功能权限。",
                       "Check the fingerprint in the system panel. To trust this certificate, change only Code Signing. This grants no screen recording or accessibility permissions."))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if guide.checking { ProgressView().controlSize(.small) }
                Spacer()
                Button(canReview && !guide.reviewed ? t("跳过", "Skip") : t("完成", "Done")) { guide.close() }
                    .keyboardShortcut(.cancelAction)
                if canReview {
                    Button(t("查看证书与信任设置…", "Review Certificate…")) {
                        guide.inspectTrust(english: english, sessionActive: sessionActive)
                    }.buttonStyle(.borderedProminent)
                }
            }.disabled(guide.checking)
        }
        .padding(24).frame(width: 456).fixedSize(horizontal: false, vertical: true)
    }
}
