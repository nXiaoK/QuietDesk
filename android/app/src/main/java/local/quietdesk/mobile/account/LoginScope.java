package local.quietdesk.mobile.account;

import java.net.URI;
import org.json.JSONObject;

import static local.quietdesk.mobile.account.AccountActivity.data;
import static local.quietdesk.mobile.account.AccountActivity.object;

/** Bind commands and delayed replies to the precise login that created them. */
public record LoginScope(String server, String account, String device, long epoch) {
    public static LoginScope from(JSONObject state) {
        if (state == null || !"loggedIn".equals(state.optString("phase"))) return null;
        String origin = object(state, "server").optString("url");
        String user = object(state, "account").optString("id");
        String uuid = object(state, "device").optString("uuid");
        long epoch = state.optLong("directoryEpoch", -1);
        if (origin.isEmpty() || user.isEmpty() || uuid.isEmpty() || epoch < 0) return null;
        return new LoginScope(origin, user, uuid, epoch);
    }

    public JSONObject scope() {
        return data("server", server, "account", account, "device", device, "directoryEpoch", epoch);
    }

    // The signed server info can name a distinct web origin. Only the exact
    // one-time URL returned for the requested destination may leave the app.
    public static boolean validLink(JSONObject snapshot, String link, String section) {
        String web = object(snapshot, "server").optString("webURL");
        try {
            URI address = URI.create(link);
            String host = address.getHost();
            if (host == null || address.getUserInfo() != null || address.getRawQuery() != null ||
                    web.isEmpty() || !link.startsWith(web + "/link/")) return false;
            if (!"https".equals(address.getScheme()) && !("http".equals(address.getScheme()) &&
                    ("localhost".equals(host) || "127.0.0.1".equals(host) || "[::1]".equals(host)))) return false;
            String token = link.substring(web.length() + 6);
            return token.matches("[A-Za-z0-9_-]{43}" + (section.isEmpty() ? "" : "#" + java.util.regex.Pattern.quote(section)));
        } catch (IllegalArgumentException invalid) { return false; }
    }
}
