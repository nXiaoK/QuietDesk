package local.quietdesk.mobile.account;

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
        if (!OfficialAccount.isOrigin(origin) || user.isEmpty() || uuid.isEmpty() || epoch < 0) return null;
        return new LoginScope(origin, user, uuid, epoch);
    }

    public JSONObject scope() {
        return data("server", server, "account", account, "device", device, "directoryEpoch", epoch);
    }

    // Only accept one-time tokens for the official account and requested destination.
    public static boolean validLink(JSONObject snapshot, String link, String section) {
        String web = object(snapshot, "server").optString("webURL");
        return from(snapshot) != null && OfficialAccount.isWebLink(web, link, section);
    }
}
