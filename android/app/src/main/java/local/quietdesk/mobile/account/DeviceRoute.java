package local.quietdesk.mobile.account;

import android.content.Intent;
import org.json.JSONArray;
import org.json.JSONObject;
import static local.quietdesk.mobile.account.AccountActivity.object;

/** A directory selection, scoped to one login and one numeric ID binding. */
public record DeviceRoute(String server, String account, String local, long epoch, String uuid, int nid) {
    public static DeviceRoute of(JSONObject state, JSONObject peer) {
        return new DeviceRoute(object(state, "server").optString("url"), object(state, "account").optString("id"),
                object(state, "device").optString("uuid"), state.optLong("directoryEpoch", -1),
                peer.optString("uuid"), peer.optInt("nid"));
    }

    public JSONObject resolve(JSONObject state) {
        if (!"loggedIn".equals(state.optString("phase")) || uuid.isEmpty() || local.isEmpty() || account.isEmpty()
                || server.isEmpty() || AccountActivity.formatDeviceId(nid).isEmpty()) return null;
        JSONArray revoked = state.optJSONArray("revoked");
        if (revoked != null) for (int i = 0; i < revoked.length(); i++) {
            if (uuid.equalsIgnoreCase(revoked.optString(i))) return null;
        }
        JSONArray devices = state.optJSONArray("devices");
        if (devices != null) for (int i = 0; i < devices.length(); i++) {
            JSONObject device = devices.optJSONObject(i);
            if (device != null && !device.optBoolean("self") && device.optInt("nid") == nid
                    && equals(of(state, device))) return device;
        }
        return null;
    }

    public static boolean available(JSONObject peer) {
        return peer != null && peer.optBoolean("online") && "connectable".equals(peer.optString("status"));
    }

    public Intent put(Intent intent) {
        return intent.putExtra("directory.server", server).putExtra("directory.account", account)
                .putExtra("directory.local", local).putExtra("directory.epoch", epoch)
                .putExtra("directory.uuid", uuid).putExtra("directory.nid", nid);
    }

    public static DeviceRoute read(Intent intent) {
        return new DeviceRoute(value(intent, "server"), value(intent, "account"), value(intent, "local"),
                intent.getLongExtra("directory.epoch", -1), value(intent, "uuid"), intent.getIntExtra("directory.nid", 0));
    }

    private static String value(Intent intent, String key) {
        String text = intent.getStringExtra("directory." + key);
        return text == null ? "" : text;
    }
}
