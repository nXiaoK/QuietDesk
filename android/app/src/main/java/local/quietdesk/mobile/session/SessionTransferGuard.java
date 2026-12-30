package local.quietdesk.mobile.session;

import android.app.AlertDialog;
import android.widget.Toast;
import java.util.UUID;
import java.util.function.Consumer;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.TrafficConfirmation;
import local.quietdesk.mobile.account.AccountManager;
import local.quietdesk.mobile.account.LoginScope;
import org.json.JSONException;
import org.json.JSONObject;

/** The clipboard data channel can be metered even if the picture is peer-to-peer. */
final class SessionTransferGuard {
    record Route(String scope, String billing, LoginScope login) {}
    private final SessionActivity host;
    private Route route;
    private Consumer<Boolean> pending;
    private AlertDialog dialog;
    private int revision;

    SessionTransferGuard(SessionActivity host) { this.host = host; }

    void connected(JSONObject event) {
        reset();
        String scope = event.optString("fileScope"), billing = event.optString("fileBilling");
        if (!identifier(scope) || !billing.matches("free|mutual|platform")) return;
        LoginScope login = host.engine.bookmark.activeLogin();
        if (!billing.equals("free") && login == null) return;
        route = new Route(scope, billing, login);
    }

    static boolean identifier(String key) {
        try {
            UUID id = UUID.fromString(key);
            return !id.equals(new UUID(0, 0)) && id.toString().equals(key);
        } catch (IllegalArgumentException bad) { return false; }
    }

    Route current() {
        if (route == null || host.isFinishing() || host.isDestroyed() || !host.peer.connected) return null;
        if (route.login != null && !route.login.equals(host.engine.bookmark.activeLogin())) return null;
        return route;
    }

    void reset() {
        route = null;
        finish(false);
    }

    void cancel() { finish(false); }

    private void finish(boolean yes) {
        ++revision;
        if (dialog != null) dialog.dismiss();
        dialog = null;
        Consumer<Boolean> result = pending;
        pending = null;
        if (result != null) result.accept(yes);
    }

    void confirm(Route binding, long bytes, Consumer<Boolean> continuation) {
        if (!host.files.resumed || binding == null || binding != current() || bytes < 0 || pending != null) {
            message(pending != null ? R.string.op_transfer_busy : R.string.op_transfer_retry);
            continuation.accept(false);
        } else if (binding.billing.equals("free")) {
            continuation.accept(true);
        } else {
            pending = continuation;
            read(++revision, binding, bytes, null);
        }
    }

    private void read(int request, Route binding, long bytes, JSONObject approved) {
        try {
            JSONObject params = new JSONObject().put("action", "read").put("scope", binding.login.scope());
            AccountManager.get(host).call("account.relayHub", params, (hub, error) -> {
                if (revision != request || pending == null) return;
                if (current() != binding || !host.files.resumed) {
                    finish(false);
                    return;
                }
                JSONObject prefs = hub == null ? null : hub.optJSONObject("preferences");
                JSONObject fresh = quote(hub, binding.billing, bytes);
                if (!error.isEmpty() || fresh == null) {
                    message(prefs != null && prefs.optBoolean("ownOnly") ? R.string.op_transfer_policy : R.string.op_transfer_denied);
                    finish(false);
                } else if (approved != null) {
                    boolean same = fresh.optLong("revision") == approved.optLong("revision")
                            && fresh.optLong("threshold") == approved.optLong("threshold")
                            && fresh.optLong("consumptionRevision") == approved.optLong("consumptionRevision");
                    if (!same) message(R.string.op_transfer_retry);
                    finish(same);
                } else {
                    dialog = TrafficConfirmation.ask(host, fresh, (yes, second) -> {
                        if (revision != request || pending == null) return;
                        dialog = null;
                        if (binding != current() || !yes || (fresh.optBoolean("second") && !second)) finish(false);
                        else read(request, binding, bytes, fresh);
                    });
                }
            });
        } catch (JSONException invalid) { finish(false); }
    }

    static JSONObject quote(JSONObject hub, String billing, long bytes) {
        if (hub == null || bytes < 0 || !(billing.equals("platform") || billing.equals("mutual"))) return null;
        try {
            JSONObject preferences = hub.getJSONObject("preferences");
            long threshold = Long.parseLong(preferences.getString("threshold"));
            if (preferences.getBoolean("ownOnly") || threshold <= 0 || threshold > 1L << 40) return null;
            boolean platform = billing.equals("platform");
            long available = Long.parseLong(hub.getString("available"));
            long daily = Long.parseLong(hub.getString("platformDaily"));
            long remaining = Long.parseLong(hub.getString("platformRemaining"));
            if (available < 0 || daily < 0 || remaining < 0 || remaining > daily) return null;
            if (!platform && (!hub.getBoolean("consume") || !hub.getBoolean("canConsume") || available == 0)) return null;
            if (platform && daily > 0 && remaining == 0) return null;
            JSONObject grant = new JSONObject().put("purpose", "files").put("estimate", Long.toString(bytes)).put("platform", platform);
            return new JSONObject().put("grant", grant).put("desktopFile", true).put("second", bytes > threshold)
                    .put("available", available).put("platformDaily", daily).put("platformRemaining", remaining)
                    .put("threshold", threshold).put("revision", preferences.getLong("revision"))
                    .put("consumptionRevision", hub.getLong("consumptionRevision"));
        } catch (JSONException | NumberFormatException invalid) { return null; }
    }

    private void message(int text) {
        if (!host.isFinishing() && !host.isDestroyed()) Toast.makeText(host, text, Toast.LENGTH_LONG).show();
    }
}
