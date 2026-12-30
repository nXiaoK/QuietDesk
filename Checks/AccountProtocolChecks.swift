import Foundation
import QuietDeskCore

func runAccountProtocolChecks() {
    run("Official account web links require an exact HTTPS origin with system TLS") {
        let origin = OfficialAccount.origin
        for source in [origin, origin + ":443", origin.uppercased()] {
            try check(OfficialAccount.isOrigin(source), "Rejected official origin")
            for path in ["/register", "/forgot", "/verify?code=123#nodes", "/#billing"] {
                try check(OfficialAccount.webURL(source + path) != nil, "Rejected official page")
            }
        }
        for invalid in ["http://desk.xiaok.eu.org", "http://127.0.0.1", origin + ".invalid", origin + ".",
                        origin + ":8443", origin + ":0443", origin + ":", "https://%64esk.xiaok.eu.org",
                        "https://user@desk.xiaok.eu.org", origin + "@example.invalid", origin + "\\@example.invalid",
                        origin + "\n", "https://desk.xiaoK.eu.org"] {
            try check(!OfficialAccount.isOrigin(invalid) && OfficialAccount.webURL(invalid + "/verify") == nil,
                      "Accepted an invalid account authority")
        }
        for suffix in ["/", "/login", "?server=other", "#fragment"] {
            try check(!OfficialAccount.isOrigin(origin + suffix), "Origin contains extra URL components")
        }
    }

    run("Official account enrollment requires a single origin and canonical token without a certificate override") {
        func encode(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let token = encode(Data(repeating: 0xff, count: 32))
        func link(_ source: String) -> String {
            "quietdesk://enroll?s=" + encode(Data(source.utf8)) + "&t=" + token
        }
        let official = link(OfficialAccount.origin)
        try check(OfficialAccount.isEnrollmentLink(official) && OfficialAccount.isEnrollmentLink(link(OfficialAccount.origin + ":443")),
                  "Rejected official enrollment invitation")
        for invalid in [link("https://example.invalid"), link(OfficialAccount.origin + ":8443"),
                        link(OfficialAccount.origin + "@example.invalid"), link("http://localhost"),
                        official + "&f=" + String(repeating: "a", count: 64), official + "&t=" + token,
                        official + "&s=extra", official + "&other=extra", official + "#fragment",
                        String(official.dropLast()), official + "=", official + "&"] {
            try check(!OfficialAccount.isEnrollmentLink(invalid), "Accepted unsafe enrollment data")
        }
    }

    run("Tool traffic approvals are bound to target, price class and size and never saved") {
        let json = """
        {"kind":"relay","node":"rfixture","endpoint":"tls://desk.test:4100","deviceID":"11111111-1111-4111-8111-111111111111",
        "traffic":{"available":"600000000","platformRemaining":"0","platformDaily":"0","threshold":"524288000","second":true,
        "grant":{"purpose":"port","target":"11111111-1111-4111-8111-111111111111","node":"rfixture","estimate":"-1","platform":true,"revision":4,"confirmed":false,"largeConfirmed":false}}}
        """
        let route = try JSONDecoder().decode(AccountRoutePlan.Route.self, from: Data(json.utf8))
        guard let price = route.traffic else { throw DeskError.invalid("Missing guard") }
        try check(price.matches(.init(.port), route: route) && !price.matches(.init(.files), route: route), "Wrong grant scope")
        try check(price.needsSecondConfirmation(for: nil) && price.needsSecondConfirmation(for: 524288001) && !price.needsSecondConfirmation(for: 524288000), "Threshold boundary")
        try rejects("Unbounded transfer authorized without second consent") { _ = try price.approving(secondDecision: false) }
        let allowed = try price.approving(secondDecision: true)
        try check(allowed.confirmed && allowed.largeConfirmed, "Confirmation lost")
        let saved = String(decoding: try JSONEncoder().encode(route), as: UTF8.self)
        try check(!saved.contains("traffic") && !saved.contains("confirmed"), "Grant persisted")
    }

    run("Account addresses use a canonical nine-digit ID and stay out of invitations") {
        let address = try AccountAddress.parsed("QD:123-456 789")
        try check(address?.nid == 123456789 && address?.canonicalAddress == "qd:123456789"
                  && address?.displayName == "123 456 789", "Account address did not round trip")
        try check(try AccountAddress.parsed("custom:100.64.0.1") == nil, "Unsupported address matched the account prefix")
        try rejects("Accepted an account ID with a leading zero") { _ = try AccountAddress.parsed("qd:023456789") }
        try rejects("Accepted an account ID containing non-ASCII digits") { _ = try AccountAddress.parsed("qd:12345678９") }
        let key = try PairingKey.generate()
        try rejects("Included an account address in an invitation") {
            _ = try ConnectionInvitation(address: "qd:123456789", port: 5908, key: key)
        }
    }

    run("Account credentials cross the bridge with padded Base64, UUID and scope") {
        let id = UUID()
        let bytes = Data(repeating: 0xf1, count: 32)
        let credential = try AccountSessionCredential(id: id, key: bytes, scope: .full, exp: 2000000000, persistent: false)
        let encoded = try JSONEncoder().encode(credential)
        let fields = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        let encodedKey = fields?["key"] as? String
        try check(encodedKey == bytes.base64EncodedString() && encodedKey?.hasSuffix("=") == true,
                  "Account credential did not use padded Base64")
        try check(fields?["id"] as? String == id.uuidString.lowercased(), "Account credential did not encode a canonical UUID")
        try check(try JSONDecoder().decode(AccountSessionCredential.self, from: encoded) == credential,
                  "Account credential did not round trip")
        let key = credential.pairingKey
        try check(key.scope == .full && key.approvedConnectionID == id && key.data == bytes, "Account key lost scope or identity")
        let legacy = try PairingKey.generate()
        try check(legacy.approvedConnectionID == nil && ApprovedConnectionCredential(id: UUID(), key: legacy).scope == .desktop,
                  "Legacy key or approval defaults changed")
    }

    run("Platform relay inventory snapshot and presentation helpers decode and format cleanly") {
        let json = """
        {
          "rev": 7,
          "phase": "loggedIn",
          "server": {"url":"https://desk.example","name":"Desk","reachable":true,"pinned":false,"registration":"closed","webURL":"https://desk.example","features":{"platformRelay":false,"idConnect":true}},
          "login": {"stage":"idle","userCode":"","expiresAt":0,"error":null},
          "account": {"id":"11111111-1111-4111-8111-111111111111","username":"alice","displayName":"Alice"},
          "device": {"uuid":"22222222-2222-4222-8222-222222222222","nid":123456789,"name":"Mac","certExp":2000000000},
          "devices": [],
          "settings": {"accountDirect":true,"confirmAccountDirect":false},
          "revoked": [],
          "notices": []
        }
        """
        let snapshot = try JSONDecoder().decode(AccountStateSnapshot.self, from: Data(json.utf8))
        try check(!AccountLinePresentation.showsPlatformRelays(snapshot), "Snapshot without relays exposed relay inventory")
        let input = json.replacingOccurrences(of: #""platformRelay":false"#, with: #""platformRelay":true,"platformRelayList":true"#)
        var object = try JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any] ?? [:]
        object["platformRelays"] = [
            ["id": "ra", "name": "East", "state": "future", "enabled": true],
            ["id": "rb", "name": "West", "state": "ready", "enabled": false, "region": "West", "registered": true]
        ] as [[String: Any]]
        let peers = ["Mac", "Host A", "Host B"].enumerated().map { index, name in
            AccountPeerState(uuid: UUID(), nid: 123456789 + index, name: name, platform: "macos",
                             isSelf: index == 0, online: true, status: .connectable, relayNode: "ra")
        }
        object["devices"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(peers))
        let relays = try JSONDecoder().decode(AccountStateSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
        let nodes = relays.platformRelays ?? []
        try check(relays.server.features.platformRelayList == true && AccountLinePresentation.showsPlatformRelays(relays) && nodes.count == 2, "Missing inventory")
        try check(nodes[0].registered == nil && nodes[0].region == nil && nodes[1].registered == true, "Optional node fields")
        try check(nodes.map(AccountLinePresentation.relayTitle) == ["暂不可用", "已停用"], "Unknown or locally disabled state")
        try check(AccountLinePresentation.registeredPeers("ra", in: relays) == "Host A、Host B" &&
                  AccountLinePresentation.registeredPeers("rb", in: relays) == "—", "Registration membership")
        try check(AccountLinePresentation.relayWarning(nodes)?.contains("当前均不可用") == true &&
                  AccountLinePresentation.relayWarning([nodes[1]])?.contains("已停用全部") == true, "Relay warnings")
        let ready = AccountPlatformRelayState(id: "rc", name: "Ready", state: "ready", enabled: true)
        let retired = AccountPlatformRelayState(id: "rd", name: "Retired", state: "disabled", enabled: true)
        try check(AccountLinePresentation.relayWarning([ready]) == nil && AccountLinePresentation.relayTitle(ready) == "可用" &&
                  AccountLinePresentation.relayTitle(retired) == "管理员已停用", "Administrative state")
    }
}
