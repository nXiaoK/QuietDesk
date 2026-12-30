package local.quietdesk.mobile.storage;

import java.nio.file.Files;
import java.nio.file.Path;
import java.util.HashMap;
import java.util.Map;
import org.json.JSONArray;
import org.json.JSONObject;

/** Isolated storage checks using synthetic access keys, without Android Keystore or network access. */
public final class RelayNodeStoreTest {
    private static final class Memory implements RelayNodeStore.Secrets {
        private final Map<String, String> entries = new HashMap<>();
        public String loadRelayAccessKey(String id) { return entries.get(id); }
        public void saveRelayAccessKey(String id, String key) { entries.put(id, key); }
        public void deleteRelayAccessKey(String id) { entries.remove(id); }
    }

    private static void check(boolean ok, String message) {
        if (!ok) throw new AssertionError(message);
    }

    public static void main(String[] args) throws Exception {
        Path directory = Files.createTempDirectory(Path.of(args[0]), "synthetic-relays-");
        Path file = directory.resolve("relay_nodes.json");
        Memory keys = new Memory();
        String endpoint = "tls://relay.example.invalid:443";
        check(endpoint.equals(RelayNodeStore.relayURI("RELAY.Example.invalid.:0443")), "DNS root dot");
        for (String bad : new String[]{"host..", "a..b", ".host", ".", "a b", "host:+443"}) {
            check(RelayNodeStore.relayURI(bad) == null, "bad endpoint " + bad);
        }
        check("::ffff:1.2.3.4".equals(RelayNodeStore.canonicalIPv6(new byte[]{1, 2, 3, 4})), "mapped IPv4");
        check("::ffff:1.2.3.4".equals(RelayNodeStore.canonicalIPv6(
                new byte[]{0,0,0,0,0,0,0,0,0,0,-1,-1,1,2,3,4})), "mapped IPv6");
        check("2001:db8::1".equals(RelayNodeStore.canonicalIPv6(
                new byte[]{32,1,13,-72,0,0,0,0,0,0,0,0,0,0,0,1})), "compressed IPv6");
        check("1::2:0:0:3:4".equals(RelayNodeStore.canonicalIPv6(
                new byte[]{0,1,0,0,0,0,0,2,0,0,0,0,0,3,0,4})), "first equal run");
        check("::".equals(RelayNodeStore.canonicalIPv6(new byte[16])), "IPv6 unspecified");
        String access = "a".repeat(64), synced = "b".repeat(64), pin = "c".repeat(64);
        JSONObject row = new JSONObject().put("id", "rc_abcdefghijklmnopqrstuv").put("name", "Account")
                .put("address", endpoint).put("accessKey", synced).put("certSHA256", pin);
        JSONObject state = new JSONObject().put("phase", "loggedOut")
                .put("server", new JSONObject().put("url", "https://desk.xiaok.eu.org"))
                .put("account", new JSONObject().put("id", "owner")).put("relayConfigs", new JSONArray().put(row));
        RelayNodeStore store = new RelayNodeStore(directory.toFile(), keys, () -> state);
        var first = store.upsert("RELAY.example.invalid.", "Local", access, "", "", "off");
        check(endpoint.equals(first.endpoint) && store.find("relay.example.invalid.") == first, "saved DNS alias");
        String grouped = String.join("-", java.util.Collections.nCopies(8, "AAAAAAAA"));
        keys.entries.replaceAll((slot, old) -> grouped);
        String registrationKey = store.resolvedNodes().get(0).hostRegistration().getString("accessKeyBase64");
        byte[] expected = new byte[32];
        java.util.Arrays.fill(expected, (byte) 0xaa);
        check(java.util.Arrays.equals(expected, java.util.Base64.getDecoder().decode(registrationKey)), "grouped host key");
        keys.entries.replaceAll((slot, old) -> access);
        String code = RelayCode.encode(first, access);
        check(RelayCode.parse(code).key.equals(access) && RelayCode.parse(code + "|") == null, "QR");
        check(store.resolvedNodes().size() == 1 && access.equals(store.resolve(endpoint, "").accessKey), "logged out");
        state.put("phase", "loggedIn");
        var account = store.list().get(1);
        String binding = account.accountRelayID;
        check(!binding.isEmpty() && RelayCode.encode(account, synced) == null, "account key export");
        check(store.resolvedNodes().size() == 1 && access.equals(store.resolvedNodes().get(0).accessKey), "registration");
        JSONObject config = new JSONObject();
        store.resolve(endpoint, binding).addViewerCredentials(config);
        check(pin.equals(config.getString("relayCertSHA256")) && synced.equals(config.getString("relayAccessKey")), "pin");
        int[] changes = {0};
        store.addListener(() -> changes[0]++);
        check(store.setEnabled(first, false) && !store.setEnabled(first, true) && changes[0] == 1, "stale toggle");
        store = new RelayNodeStore(directory.toFile(), keys, () -> state);
        check(store.resolve(endpoint, "") == null && store.selectableNodes().size() == 1 &&
                synced.equals(store.resolvedNodes().get(0).accessKey), "disabled local stole synced route");
        var edited = store.upsert("tls://RELAY.example.invalid.:443", "Edited", access, "", "", "automatic");
        check(store.list().size() == 2 && keys.entries.size() == 1, "duplicate DNS alias");
        check(!edited.enabled && store.setEnabled(edited, true), "edit or re-enable");
        check(store.remove(endpoint) && store.resolve(endpoint, "") == null && keys.entries.isEmpty(), "removed key fallback");
        store.upsert(endpoint, "Restored", access, "", "", "on");
        String metadata = Files.readString(file);
        check(!metadata.contains(access) && !metadata.contains(synced) && !metadata.contains(binding), "secret on disk");
        state.put("phase", "loggedOut");
        check(store.resolve(endpoint, binding) == null && access.equals(store.resolve(endpoint, "").accessKey), "logout");
        check(store.remove(endpoint) && store.list().isEmpty() && store.resolvedNodes().isEmpty(), "delete");
        Files.delete(file);
        Files.delete(directory);
        System.out.println("PASS Android QR, local relay lifecycle, credential isolation, host registration and logout");
    }
}
