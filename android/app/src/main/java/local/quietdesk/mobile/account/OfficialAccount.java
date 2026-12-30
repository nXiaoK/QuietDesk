package local.quietdesk.mobile.account;

import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.util.Base64;

/** Account URLs and enrollment tokens use a single HTTPS origin. Relay URLs are independent. */
public final class OfficialAccount {
    public static final String ORIGIN = "https://desk.xiaok.eu.org";

    private OfficialAccount() {}

    static boolean isOrigin(String raw) {
        return raw != null && raw.chars().allMatch(c -> c < 128) &&
                (ORIGIN.equalsIgnoreCase(raw) || (ORIGIN + ":443").equalsIgnoreCase(raw));
    }

    static boolean isPage(String raw) {
        if (raw == null) return false;
        try {
            URI uri = URI.create(raw);
            return uri.getHost() != null && uri.getRawUserInfo() == null &&
                    isOrigin(uri.getScheme() + "://" + uri.getRawAuthority());
        } catch (IllegalArgumentException invalid) {
            return false;
        }
    }

    static boolean isWebLink(String web, String link, String section) {
        if (!isOrigin(web) || !isPage(link) || !link.startsWith(web + "/link/")) return false;
        String token = link.substring(web.length() + 6);
        return token.matches("[A-Za-z0-9_-]{43}" + (section.isEmpty() ? "" : "#" + java.util.regex.Pattern.quote(section)));
    }

    static boolean isEnrollmentLink(String raw) {
        String prefix = "quietdesk://enroll?";
        if (raw == null || !raw.startsWith(prefix) || raw.length() > 512) return false;
        String[] params = raw.substring(prefix.length()).split("&", -1);
        if (params.length != 2) return false;
        String server = null;
        byte[] token = null;
        try {
            for (String param : params) {
                if (param.startsWith("s=") && server == null) {
                    server = new String(decode(param.substring(2)), StandardCharsets.US_ASCII);
                } else if (param.startsWith("t=") && token == null) {
                    token = decode(param.substring(2));
                } else return false;
            }
            return isOrigin(server) && token != null && token.length == 32;
        } catch (IllegalArgumentException malformed) {
            return false;
        }
    }

    private static byte[] decode(String encoded) {
        byte[] bytes = Base64.getUrlDecoder().decode(encoded);
        if (!Base64.getUrlEncoder().withoutPadding().encodeToString(bytes).equals(encoded)) {
            throw new IllegalArgumentException();
        }
        return bytes;
    }
}
