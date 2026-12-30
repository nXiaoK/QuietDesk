package local.quietdesk.mobile.storage;

import android.util.Base64;
import java.nio.charset.StandardCharsets;
import java.util.Locale;

/** Offline relay transfer. Never accepted as a connect, sign-in or enrollment URL. */
public final class RelayCode {
    private static final String PREFIX = "quietdesk-relay:1|";
    private static final int BASE64 = Base64.URL_SAFE | Base64.NO_WRAP | Base64.NO_PADDING;
    final String endpoint, name, key, fingerprint, assist;

    private RelayCode(String address, String label, String access, String pin, String mode) {
        endpoint = address;
        name = label;
        key = access;
        fingerprint = pin;
        assist = mode;
    }

    public static RelayCode parse(String raw) {
        if (raw == null || raw.length() > 512 || !raw.startsWith(PREFIX) || !raw.matches("[!-~]+")) return null;
        String[] fields = raw.substring(PREFIX.length()).split("\\|", -1);
        if (fields.length != 5 || !fields[0].startsWith("tls://") || fields[0].length() > 272
                || !fields[1].matches("[0-9a-fA-F]{64}") || !fields[2].matches("(?:[0-9a-fA-F]{64})?")
                || !fields[3].matches("automatic|on|off") || !fields[4].matches("[a-zA-Z0-9_-]{0,214}")) return null;
        String endpoint = RelayNodeStore.relayURI(fields[0]);
        if (endpoint == null) return null;
        try {
            String name = new String(Base64.decode(fields[4], BASE64), StandardCharsets.UTF_8);
            if (!validName(name) || !encoded(name).equals(fields[4])) return null;
            return new RelayCode(endpoint, name, fields[1].toLowerCase(Locale.ROOT), fields[2].toLowerCase(Locale.ROOT), fields[3]);
        } catch (IllegalArgumentException malformed) { return null; }
    }

    static boolean validName(String raw) {
        return raw.codePointCount(0, raw.length()) <= 40 && raw.codePoints().noneMatch(c ->
                Character.isISOControl(c) || Character.getType(c) == Character.FORMAT ||
                Character.getType(c) == Character.LINE_SEPARATOR || Character.getType(c) == Character.PARAGRAPH_SEPARATOR);
    }

    static String normalizedPin(String raw) {
        return raw.replace(":", "").toLowerCase(Locale.ROOT);
    }

    private static String encoded(String label) {
        return Base64.encodeToString(label.getBytes(StandardCharsets.UTF_8), BASE64);
    }

    static String encode(RelayNodeStore.RelayNode node, String access) {
        if (!node.accountRelayID.isEmpty() || access == null || access.isEmpty()) return null;
        String address = RelayNodeStore.relayURI(node.endpoint);
        if (address == null) return null;
        String pin = normalizedPin(node.fingerprint);
        if (node.pinnedCertBase64.isEmpty() != pin.isEmpty()) return null;
        String key = access.replace("-", "").toLowerCase(Locale.ROOT);
        String raw = PREFIX + address + "|" + key + "|" + pin + "|" + node.peerAssist + "|" + encoded(node.name);
        return parse(raw) == null ? null : raw;
    }
}
