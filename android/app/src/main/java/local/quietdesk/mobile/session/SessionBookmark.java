package local.quietdesk.mobile.session;

import android.widget.Toast;
import java.nio.file.FileAlreadyExistsException;
import java.util.UUID;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.account.AccountAddress;
import local.quietdesk.mobile.account.AccountManager;
import local.quietdesk.mobile.account.LoginScope;
import local.quietdesk.mobile.storage.DeviceRecordStore;
import local.quietdesk.mobile.storage.SecureCredentialStore;
import org.json.JSONObject;

/** Temporary sessions remain in memory until the viewer explicitly saves one.
 * The ID grant belongs to the signed account handshake, not a LAN identity. */
final class SessionBookmark {
    private final SessionActivity host;
    private final SessionState peer;
    private LoginScope login;
    private SecureCredentialStore.ApprovedConnection nearby;
    private JSONObject grant;
    private String confirmed = "";
    private String savedID;
    private boolean authorizedRoute;

    SessionBookmark(SessionActivity host) {
        this.host = host;
        peer = host.peer;
    }

    void nearby(SecureCredentialStore.ApprovedConnection approved) { nearby = approved; }
    void signedIn(JSONObject snapshot) { login = LoginScope.from(snapshot); }
    void route() { authorizedRoute = currentLogin(); }
    void connected(String nativeID) { confirmed = nativeID; }
    void disconnected() {
        confirmed = "";
        authorizedRoute = false;
        grant = null;
    }

    void close() {
        disconnected();
        login = null;
        nearby = null;
    }

    private boolean currentLogin() {
        return peer.accountViewer && login != null && login.equals(LoginScope.from(AccountManager.get(host).state()));
    }

    void approved(JSONObject event) {
        if (!currentLogin() || !login.account().equalsIgnoreCase(event.optString("accountId"))) return;
        String id = peer.record.id.isEmpty() ? savedID : peer.record.id;
        if (id == null) {
            grant = event;
            return;
        }
        try {
            peer.store.secrets.saveIDApproval(id, AccountAddress.deviceId(peer.record.address), event);
        } catch (Exception error) {
            Toast.makeText(host, R.string.op_save_target_failed, Toast.LENGTH_LONG).show();
        }
    }

    LoginScope activeLogin() { return authorizedRoute && currentLogin() ? login : null; }

    boolean available() {
        if (!peer.connected || savedID != null || peer.record == null || !peer.record.id.isEmpty()) return false;
        if (peer.accountViewer) return authorizedRoute && currentLogin() && AccountAddress.deviceId(peer.record.address) != 0;
        if (nearby == null || !DeviceRecordStore.acceptsNearbyAddress(peer.record, confirmed)) return false;
        try {
            UUID device = UUID.fromString(confirmed);
            return !device.equals(new UUID(0, 0)) && confirmed.equalsIgnoreCase(device.toString());
        } catch (IllegalArgumentException malformed) { return false; }
    }

    String detail() {
        return host.getString(grant != null || nearby != null ? R.string.op_save_target_auth : R.string.op_save_target_nid);
    }

    void save() {
        if (!available() || host.isFinishing()) return;
        int message;
        try {
            String name = peer.currentHostName().replaceAll("[\\p{Cc}\\u2028-\\u202e\\u2066-\\u2069]", " ").trim();
            if (name.codePointCount(0, name.length()) > 128) name = name.substring(0, name.offsetByCodePoints(0, 128));
            var saved = peer.store.saveTemporary(peer.record, name, confirmed, nearby, grant);
            savedID = saved.id;
            // Keep the security and keyboard bindings of the active session.
            // A new connection will resolve this exact saved record.
            host.getIntent().putExtra(SessionActivity.EXTRA_RECORD_ID, savedID);
            grant = null;
            nearby = null;
            message = R.string.op_saved_target;
        } catch (FileAlreadyExistsException conflict) {
            message = R.string.op_save_target_exists;
        } catch (Exception failed) {
            message = R.string.op_save_target_failed;
        }
        Toast.makeText(host, message, Toast.LENGTH_SHORT).show();
        host.panel.refreshOperationsPage(true);
    }
}
