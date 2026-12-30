package local.quietdesk.mobile.storage;

import android.content.Context;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import org.json.JSONObject;

public final class AccountHostTrustStore {
    public record Owner(String account, String device, String serverURL) {
        public static Owner fromState(JSONObject state) {
            if (!"loggedIn".equals(state.optString("phase"))) return null;
            JSONObject account = state.optJSONObject("account");
            JSONObject device = state.optJSONObject("device");
            JSONObject server = state.optJSONObject("server");
            if (account == null || device == null || server == null) return null;
            return of(account.optString("id"), device.optString("uuid"), server.optString("url"));
        }

        private static Owner of(String account, String device, String serverURL) {
            return account.isEmpty() || device.isEmpty() || serverURL.isEmpty()
                    ? null : new Owner(account, device, serverURL);
        }
    }

    public record Viewer(String id, String name, long nid) {}

    private final SecureCredentialStore secrets;

    public AccountHostTrustStore(Context context) {
        secrets = new SecureCredentialStore(context);
    }

    // Invoked from the native host. Approval keys never go through the UI event queue.
    public byte[] transact(int operation, String id, byte[] data) {
        try {
            return switch (operation) {
                case 0 -> {
                    String stored = secrets.loadHostTrust(id);
                    yield stored == null ? null : stored.getBytes(StandardCharsets.UTF_8);
                }
                case 1 -> {
                    secrets.saveHostTrust(id, new String(data, StandardCharsets.UTF_8));
                    yield new byte[0];
                }
                case 2 -> secrets.removeHostTrust(id) ? new byte[0] : null;
                default -> null;
            };
        } catch (Exception error) {
            return null;
        }
    }

    public List<Viewer> viewers(Owner owner) {
        List<Viewer> result = new ArrayList<>();
        if (owner == null) return result;
        for (String id : secrets.hostTrustIDs()) {
            JSONObject record = read(id, owner);
            if (record != null) result.add(new Viewer(id, record.optString("name"), record.optLong("nid")));
        }
        result.sort(Comparator.comparing(Viewer::name).thenComparingLong(Viewer::nid));
        return result;
    }

    public boolean revokeWhileStopped(Owner owner, String id) {
        return read(id, owner) != null && secrets.removeHostTrust(id);
    }

    public record ManualViewer(String id, String name) {}

    public List<ManualViewer> manualViewers() {
        List<ManualViewer> result = new ArrayList<>();
        for (String id : secrets.hostTrustIDs()) {
            JSONObject record = readManual(id);
            if (record != null) result.add(new ManualViewer(id, record.optString("name")));
        }
        result.sort(Comparator.comparing(ManualViewer::name).thenComparing(ManualViewer::id));
        return result;
    }

    public boolean revokeManualWhileStopped(String id) {
        return readManual(id) != null && secrets.removeHostTrust(id);
    }

    private JSONObject readManual(String id) {
        try {
            String stored = secrets.loadHostTrust(id);
            return stored == null ? null : new JSONObject(stored).optJSONObject("manual_pairing");
        } catch (Exception error) {
            return null;
        }
    }

    private JSONObject read(String id, Owner owner) {
        if (owner == null) return null;
        try {
            String stored = secrets.loadHostTrust(id);
            if (stored == null) return null;
            JSONObject record = new JSONObject(stored);
            JSONObject binding = record.getJSONObject("owner");
            return owner.equals(Owner.of(binding.optString("account"),
                    binding.optString("device"), binding.optString("serverUrl"))) ? record : null;
        } catch (Exception error) {
            return null;
        }
    }
}
