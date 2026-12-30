package local.quietdesk.mobile.account;

import org.json.JSONObject;

import static local.quietdesk.mobile.account.AccountActivity.data;
import static local.quietdesk.mobile.account.AccountActivity.object;

/** Captures the login that displayed a note or received an authenticated session. */
public record SessionNotesScope(String server, String account, String device, long epoch) {
    public static SessionNotesScope from(JSONObject state) {
        JSONObject server = object(state, "server");
        String url = server.optString("url");
        String account = object(state, "account").optString("id");
        String device = object(state, "device").optString("uuid");
        long epoch = state.optLong("directoryEpoch", -1);
        if (!"loggedIn".equals(state.optString("phase")) || url.isEmpty() ||
                account.isEmpty() || device.isEmpty() || epoch < 0 ||
                !object(server, "features").optBoolean("sessionNotes")) return null;
        return new SessionNotesScope(url, account, device, epoch);
    }

    public boolean online(JSONObject state) {
        return equals(from(state)) && object(state, "server").optBoolean("reachable");
    }

    public void call(AccountManager manager, String action, String session, String body,
                     AccountManager.Completion completion) {
        manager.call("account.sessionNotes", data("server", server, "account", account, "device", device,
                "directoryEpoch", epoch, "request", data("action", action, "session", session, "body", body)), completion);
    }
}
