package local.quietdesk.mobile.storage;

import android.content.Context;
import android.net.InetAddresses;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.util.UUID;
import java.util.function.Supplier;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Base64;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import local.quietdesk.mobile.MobileStrings;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.account.AccountManager;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/**
 * Persists configured self-hosted Relay Nodes (`relay_nodes.json`) while keeping 256-bit
 * access keys encrypted in `SecureCredentialStore` (AndroidKeyStore AES-GCM).
 */
public final class RelayNodeStore {
    // A settings screen, a viewer and a foreground service can coexist.
    // All of them must see the same committed node / credential pair.
    private static RelayNodeStore shared;

    static synchronized RelayNodeStore shared(Context context, SecureCredentialStore secrets) {
        if (shared == null) shared = new RelayNodeStore(context, secrets);
        return shared;
    }

    public static final class RelayNode {
        public final String endpoint;
        public final String name;
        public final String pinnedCertBase64;
        public final String fingerprint;
        public final String peerAssist; // "automatic", "on", "off"
        public final String accountRelayID;
        public final boolean enabled;
        private final String keyVersion;

        public RelayNode(
                String endpoint,
                String name,
                String pinnedCertBase64,
                String fingerprint,
                String peerAssist) {
            this(endpoint, name, pinnedCertBase64, fingerprint, peerAssist, "");
        }

        private RelayNode(String endpoint, String name, String pinnedCertBase64, String fingerprint,
                          String peerAssist, String accountRelayID) {
            this(endpoint, name, pinnedCertBase64, fingerprint, peerAssist, accountRelayID, "", true);
        }

        private RelayNode(String endpoint, String name, String pinnedCertBase64, String fingerprint,
                          String peerAssist, String accountRelayID, String keyVersion, boolean enabled) {
            this.enabled = enabled;
            this.keyVersion = keyVersion;
            this.endpoint = endpoint == null ? "" : endpoint.trim();
            this.name = name == null ? "" : name.trim();
            this.pinnedCertBase64 = pinnedCertBase64 == null ? "" : pinnedCertBase64.trim();
            this.fingerprint = fingerprint == null ? "" : fingerprint.trim();
            this.peerAssist = (peerAssist == null || peerAssist.isEmpty()) ? "automatic" : peerAssist;
            this.accountRelayID = accountRelayID;
        }

        private String keyAccount() {
            String id = accountKey(endpoint);
            return keyVersion.isEmpty() ? id : id + "." + keyVersion;
        }

        public String displayTitle() {
            String title = name.isEmpty() ? endpoint : (name + " (" + endpoint + ")");
            return MobileStrings.get(accountRelayID.isEmpty() ? R.string.record_relay_local : R.string.record_relay_account, title);
        }

        public JSONObject toJson() throws JSONException {
            JSONObject obj = new JSONObject();
            obj.put("endpoint", endpoint);
            obj.put("name", name);
            obj.put("pinnedCertBase64", pinnedCertBase64);
            obj.put("fingerprint", fingerprint);
            obj.put("peerAssist", peerAssist);
            if (!keyVersion.isEmpty()) obj.put("keyVersion", keyVersion);
            if (!enabled) obj.put("disabled", true);
            return obj;
        }

        public static RelayNode fromJson(JSONObject obj) throws JSONException {
            if (obj.has("disabled") && !(obj.get("disabled") instanceof Boolean)) throw new JSONException("Invalid relay state");
            String version = obj.optString("keyVersion");
            if (!version.isEmpty() && !UUID.fromString(version).toString().equals(version))
                throw new JSONException("Invalid key reference");
            return new RelayNode(
                    obj.getString("endpoint"),
                    obj.optString("name", ""),
                    obj.optString("pinnedCertBase64", ""),
                    obj.optString("fingerprint", ""),
                    obj.optString("peerAssist", "automatic"), "", version, !obj.optBoolean("disabled"));
        }
    }

    public static final class Resolved {
        public final RelayNode node;
        public final String accessKey;

        private Resolved(RelayNode node, String accessKey) {
            this.node = node;
            this.accessKey = accessKey;
        }

        public boolean sameAccountCredentials(Resolved current) {
            return current != null && node != null && current.node != null && !node.accountRelayID.isEmpty()
                    && node.accountRelayID.equals(current.node.accountRelayID)
                    && node.endpoint.equals(current.node.endpoint) && node.fingerprint.equals(current.node.fingerprint)
                    && accessKey.equals(current.accessKey);
        }

        /** Only the local JNI host receives this request. Stored pairing keys
         * use groups of eight hex digits, synced access keys are ungrouped. */
        public JSONObject hostRegistration() throws JSONException {
            String hex = accessKey.replace("-", "");
            if (!hex.matches("[0-9a-fA-F]{64}")) throw new JSONException("Invalid relay key");
            byte[] bytes = new byte[32];
            for (int i = 0; i < bytes.length; i++) {
                bytes[i] = (byte) Integer.parseInt(hex.substring(i * 2, i * 2 + 2), 16);
            }
            JSONObject item = new JSONObject().put("endpoint", node.endpoint).put("peerAssist", node.peerAssist)
                    .put("accessKeyBase64", Base64.getEncoder().encodeToString(bytes));
            if (!node.pinnedCertBase64.isEmpty()) item.put("pinnedCertDerBase64", node.pinnedCertBase64);
            if (!node.fingerprint.isEmpty()) item.put("pinnedCertSha256Hex", node.fingerprint);
            return item;
        }

        public void addViewerCredentials(JSONObject config) throws JSONException {
            config.put("relayAccessKey", accessKey);
            if (node == null) return;
            config.put("relayPeerAssist", node.peerAssist);
            if (!node.pinnedCertBase64.isEmpty()) config.put("relayPinnedCert", node.pinnedCertBase64);
            if (!node.fingerprint.isEmpty()) {
                config.put("relayCertSHA256", node.fingerprint);
            }
        }
    }

    interface Secrets {
        String loadRelayAccessKey(String id);
        void saveRelayAccessKey(String id, String accessKey) throws Exception;
        void deleteRelayAccessKey(String id);
    }

    private final Supplier<JSONObject> accountState;
    private final File storageFile;
    private final Secrets secrets;
    private final List<RelayNode> nodes = new ArrayList<>();
    private boolean damaged;
    private final Set<Runnable> localChanges = new HashSet<>();

    public synchronized void addListener(Runnable listener) { localChanges.add(listener); }
    public synchronized void removeListener(Runnable listener) { localChanges.remove(listener); }

    private void notifyLocalChanges() {
        for (Runnable listener : List.copyOf(localChanges)) listener.run();
    }

    public RelayNodeStore(Context context, SecureCredentialStore secrets) {
        this(context.getFilesDir(), secrets, AccountManager.get(context.getApplicationContext())::state);
    }

    RelayNodeStore(File directory, Secrets secrets, Supplier<JSONObject> accountState) {
        this.storageFile = new File(directory, "relay_nodes.json");
        this.accountState = accountState;
        this.secrets = secrets;
        load();
    }

    public synchronized List<RelayNode> list() {
        List<RelayNode> result = new ArrayList<>(nodes);
        for (Resolved entry : accountNodes()) result.add(entry.node);
        return result;
    }

    /** Manual editors never read the synced node, even when the addresses coincide. */
    public synchronized RelayNode find(String endpoint) {
        return endpoint == null || endpoint.isEmpty() ? null : manualNode(endpoint);
    }

    public synchronized List<RelayNode> selectableNodes() {
        List<RelayNode> result = list();
        result.removeIf(node -> !node.enabled);
        return result;
    }

    public synchronized List<Resolved> resolvedNodes() {
        List<Resolved> result = new ArrayList<>();
        Set<String> manual = new HashSet<>();
        // A host can register a given device only once at an endpoint.
        // A disabled local node cannot suppress an independently granted account node.
        for (RelayNode node : nodes) {
            if (!node.enabled) continue;
            if (!manual.add(comparableEndpoint(node.endpoint))) continue;
            String key = secrets.loadRelayAccessKey(node.keyAccount());
            if (key != null && !key.isEmpty()) result.add(new Resolved(node, key));
        }
        for (Resolved entry : accountNodes()) {
            if (!manual.contains(comparableEndpoint(entry.node.endpoint))) result.add(entry);
        }
        return result;
    }

    public synchronized Resolved resolve(String endpoint, String requiredAccountRelayID) {
        RelayNode manual = manualNode(endpoint);
        Resolved synced = requiredAccountRelayID == null || requiredAccountRelayID.isEmpty() ? null : accountNode(endpoint);
        return choose(requiredAccountRelayID, manual, synced, () -> secrets.loadRelayAccessKey(manual.keyAccount()));
    }

    // A saved account binding requires that exact login and config, including
    // its own certificate pin. An offline entry can share the endpoint.
    static Resolved choose(String required, RelayNode manual, Resolved synced, Supplier<String> key) {
        if (required != null && !required.isEmpty()) {
            return synced != null && required.equals(synced.node.accountRelayID) ? synced : null;
        }
        if (manual == null || !manual.enabled || !manual.accountRelayID.isEmpty()) return null;
        String local = key.get();
        return local == null || local.isEmpty() ? null : new Resolved(manual, local);
    }

    /** Offline editors must never copy credentials from an account relay. */
    public synchronized String loadAccessKey(String endpoint) {
        RelayNode manual = manualNode(endpoint);
        return manual == null ? null : secrets.loadRelayAccessKey(manual.keyAccount());
    }

    private RelayNode manualNode(String endpoint) {
        String normalized = comparableEndpoint(endpoint);
        RelayNode match = null;
        for (RelayNode node : nodes) {
            if (node.endpoint.equals(endpoint)) return node;
            if (match == null && normalized.equals(comparableEndpoint(node.endpoint))) match = node;
        }
        return match;
    }

    private Resolved accountNode(String endpoint) {
        String normalized = comparableEndpoint(endpoint);
        for (Resolved entry : accountNodes()) {
            if (normalized.equals(comparableEndpoint(entry.node.endpoint))) return entry;
        }
        return null;
    }

    private List<Resolved> accountNodes() {
        return accountNodes(accountState.get());
    }

    static List<Resolved> accountNodes(JSONObject state) {
        JSONObject server = state.optJSONObject("server");
        JSONObject account = state.optJSONObject("account");
        JSONArray rows = state.optJSONArray("relayConfigs");
        if (!"loggedIn".equals(state.optString("phase")) || server == null || account == null || rows == null
                || server.optString("url").isEmpty() || account.optString("id").isEmpty() || rows.length() > 8) {
            return List.of();
        }
        String scope = accountKey(server.optString("url") + (char) 0 + account.optString("id").toLowerCase(Locale.ROOT));
        List<Resolved> result = new ArrayList<>();
        Set<String> seen = new HashSet<>();
        for (int i = 0; i < rows.length(); i++) {
            JSONObject row = rows.optJSONObject(i);
            if (row == null) continue;
            String id = row.optString("id");
            String supplied = row.optString("address");
            String endpoint = relayURI(supplied);
            String access = row.optString("accessKey");
            String pin = row.isNull("certSHA256") ? "" : row.optString("certSHA256");
            if (!id.matches("rc_[A-Za-z0-9_-]{22}") || !supplied.startsWith("tls://")
                    || endpoint == null || !access.matches("[0-9a-f]{64}")
                    || (!pin.isEmpty() && !pin.matches("[0-9a-f]{64}")) || !seen.add(endpoint)) {
                continue;
            }
            RelayNode node = new RelayNode(endpoint, row.optString("name"), "", pin, "automatic", scope + "/" + id);
            result.add(new Resolved(node, access));
        }
        return result;
    }

    private static String comparableEndpoint(String raw) {
        String canonical = relayURI(raw);
        return canonical != null ? canonical : normalizeEndpoint(raw).toLowerCase(Locale.ROOT);
    }

    public static String relayURI(String raw) {
        try {
            URI uri = URI.create(normalizeEndpoint(raw));
            String authority = uri.getRawAuthority();
            if (!"tls".equals(uri.getScheme()) || authority == null || authority.isEmpty() || authority.contains("%")
                    || authority.contains("@") || uri.getRawQuery() != null || uri.getRawFragment() != null
                    || !uri.getPath().isEmpty()) return null;
            String host;
            String portText;
            if (authority.startsWith("[")) {
                int close = authority.indexOf(']');
                if (close < 0 || !authority.substring(1, close).contains(":")) return null;
                byte[] numeric = InetAddresses.parseNumericAddress(authority.substring(1, close)).getAddress();
                host = "[" + canonicalIPv6(numeric) + "]";
                if (close + 1 < authority.length() && authority.charAt(close + 1) != ':') return null;
                portText = authority.substring(close + 1);
            } else {
                int colon = authority.indexOf(':');
                host = colon < 0 ? authority : authority.substring(0, colon);
                portText = colon < 0 ? "" : authority.substring(colon);
                if (host.endsWith(".")) host = host.substring(0, host.length() - 1);
                if (host.isEmpty() || host.startsWith(".") || host.endsWith(".") || host.contains("..")
                        || !host.codePoints().allMatch(c -> c == '.' || c == '-' || c == '_' || Character.isLetterOrDigit(c))) {
                    return null;
                }
            }
            if (!portText.isEmpty() && !portText.matches(":[0-9]{1,5}")) return null;
            int port = portText.isEmpty() ? 443 : Integer.parseInt(portText.substring(1));
            if (port < 1 || port > 65535) return null;
            return "tls://" + host.toLowerCase(Locale.ROOT) + ":" + port;
        } catch (IllegalArgumentException err) {
            return null;
        }
    }

    // Only called for bracketed IPv6 literals. Android can return four bytes
    // for a mapped IPv6 address. Keep that identity distinct from bare IPv4.
    static String canonicalIPv6(byte[] bytes) {
        if (bytes.length != 4 && bytes.length != 16) throw new IllegalArgumentException("Invalid IPv6");
        int tail = bytes.length - 4;
        boolean mapped = bytes.length == 4 || (bytes[10] == -1 && bytes[11] == -1);
        for (int i = 0; mapped && i < tail - 2; i++) mapped = bytes[i] == 0;
        if (mapped) return "::ffff:" + (bytes[tail] & 255) + "." + (bytes[tail + 1] & 255)
                + "." + (bytes[tail + 2] & 255) + "." + (bytes[tail + 3] & 255);

        // RFC 5952 compresses the first longest run of at least two zero words.
        int[] words = new int[8];
        int start = -1, longest = 1, zeros = 0;
        for (int i = 0; i < words.length; i++) {
            words[i] = ((bytes[2 * i] & 255) << 8) | (bytes[2 * i + 1] & 255);
            zeros = words[i] == 0 ? zeros + 1 : 0;
            if (zeros > longest) {
                longest = zeros;
                start = i + 1 - zeros;
            }
        }
        StringBuilder result = new StringBuilder();
        for (int i = 0; i < words.length; i++) {
            if (i == start) {
                result.append("::");
                i += longest - 1;
            } else {
                if (i > 0 && i != start + longest) result.append(':');
                result.append(Integer.toHexString(words[i]));
            }
        }
        return result.toString();
    }

    public synchronized RelayNode upsert(
            String rawEndpoint,
            String name,
            String accessKeyHex,
            String pinnedCertBase64,
            String fingerprint,
            String peerAssist) throws Exception {
        if (damaged) throw new IOException("Saved relays could not be read");
        String normalized = relayURI(rawEndpoint);
        if (normalized == null) throw new IllegalArgumentException("Invalid relay endpoint");
        RelayNode previous = manualNode(normalizeEndpoint(rawEndpoint));
        if (previous != null) normalized = previous.endpoint;
        RelayNode updated = new RelayNode(normalized, name, pinnedCertBase64, fingerprint, peerAssist,
                "", UUID.randomUUID().toString(), previous == null || previous.enabled);
        List<RelayNode> next = new ArrayList<>(nodes);
        if (previous == null) next.add(updated);
        else next.set(next.indexOf(previous), updated);
        try {
            secrets.saveRelayAccessKey(updated.keyAccount(), accessKeyHex);
            persistLocked(next);
        } catch (Exception failure) {
            secrets.deleteRelayAccessKey(updated.keyAccount());
            throw failure;
        }
        if (previous != null) secrets.deleteRelayAccessKey(previous.keyAccount());
        notifyLocalChanges();
        return updated;
    }

    public synchronized boolean setEnabled(RelayNode reviewed, boolean enabled) {
        if (damaged || reviewed == null || !reviewed.accountRelayID.isEmpty() || manualNode(reviewed.endpoint) != reviewed) {
            return false;
        }
        List<RelayNode> next = new ArrayList<>(nodes);
        next.set(next.indexOf(reviewed), new RelayNode(reviewed.endpoint, reviewed.name, reviewed.pinnedCertBase64,
                reviewed.fingerprint, reviewed.peerAssist, "", reviewed.keyVersion, enabled));
        try { persistLocked(next); }
        catch (Exception failure) { return false; }
        notifyLocalChanges();
        return true;
    }

    public synchronized boolean remove(String endpoint) {
        if (damaged) return false;
        RelayNode existing = manualNode(endpoint);
        if (existing == null) return false;
        List<RelayNode> next = new ArrayList<>(nodes);
        next.remove(existing);
        try { persistLocked(next); }
        catch (Exception failure) { return false; }
        secrets.deleteRelayAccessKey(existing.keyAccount());
        notifyLocalChanges();
        return true;
    }

    public static String normalizeEndpoint(String raw) {
        if (raw == null) return "";
        String t = raw.trim();
        if (t.isEmpty()) return "";
        if (!t.contains("://")) {
            t = "tls://" + t;
        }
        return t;
    }

    private static String accountKey(String endpoint) {
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            byte[] digest = md.digest(endpoint.getBytes(StandardCharsets.UTF_8));
            StringBuilder sb = new StringBuilder();
            for (byte b : digest) {
                sb.append(String.format("%02x", b));
            }
            return sb.toString();
        } catch (Exception e) {
            return Integer.toHexString(endpoint.hashCode());
        }
    }

    private synchronized void load() {
        nodes.clear();
        if (!storageFile.exists()) return;
        try (FileInputStream in = new FileInputStream(storageFile);
             ByteArrayOutputStream out = new ByteArrayOutputStream()) {
            byte[] buf = new byte[4096];
            int n;
            while ((n = in.read(buf)) > 0) {
                out.write(buf, 0, n);
            }
            JSONObject root = new JSONObject(new String(out.toByteArray(), StandardCharsets.UTF_8));
            JSONArray arr = root.getJSONArray("nodes");
            for (int i = 0; i < arr.length(); i++) nodes.add(RelayNode.fromJson(arr.getJSONObject(i)));
        } catch (Exception invalid) {
            nodes.clear();
            damaged = true;
        }
    }

    private void persistLocked(List<RelayNode> next) throws IOException, JSONException {
        JSONArray arr = new JSONArray();
        for (RelayNode n : next) arr.put(n.toJson());
        byte[] bytes = new JSONObject().put("nodes", arr).toString().getBytes(StandardCharsets.UTF_8);
        File draft = File.createTempFile("relay-nodes-", ".tmp", storageFile.getParentFile());
        try {
            try (FileOutputStream out = new FileOutputStream(draft)) {
                out.write(bytes);
                out.getFD().sync();
            }
            Files.move(draft.toPath(), storageFile.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
        } finally {
            draft.delete();
        }
        nodes.clear();
        nodes.addAll(next);
    }
}
