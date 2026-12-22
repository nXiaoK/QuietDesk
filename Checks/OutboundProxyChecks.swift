import Foundation
import QuietDeskCore

func runOutboundProxyChecks() {
    run("Outbound proxy drafts share validation and never restore saved credentials") {
        typealias Draft = OutboundProxySettings.Draft
        let data = Data(#"{"kind":"socks5","host":"proxy.example","port":1080,"credential":"reference"}"#.utf8)
        let profile = try JSONDecoder().decode(OutboundProxySettings.Profile.self, from: data)
        var draft = Draft(profile: profile)
        try check(draft.enabled && draft.authentication && draft.kind == .socks5 && draft.port == "1080"
                  && draft.username.isEmpty && draft.password.isEmpty, "Unexpected proxy form values")
        try rejects("Missing credentials") { _ = try draft.validated() }
        draft.username = "user"
        try rejects("Incomplete credentials") { _ = try draft.validated() }
        draft.password = "sample"
        try check(draft.validated()?.host == "proxy.example", "Valid settings rejected")
        draft.authentication = false
        try check(draft.validated()?.username == "" && draft.validated()?.password == "", "Disabled credentials leaked")
        for invalid in ["", "-1", "0", "65536", "8080x"] {
            draft.port = invalid
            try rejects("Invalid proxy port") { _ = try draft.validated() }
        }
        draft.port = "443"
        draft.host = "bad host"
        try rejects("Invalid proxy host") { _ = try draft.validated() }
        draft.enabled = false
        try check(draft.validated() == nil, "Disabled form retained a proxy")
        draft = Draft()
        try check(!draft.enabled && !draft.authentication && draft.kind == .connect && draft.host.isEmpty
                  && draft.port.isEmpty && draft.username.isEmpty && draft.password.isEmpty, "Previous scope leaked")
    }
}
