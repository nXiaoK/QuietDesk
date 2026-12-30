package local.quietdesk.mobile;

import android.content.Context;
import local.quietdesk.mobile.account.AccountActivity;
import local.quietdesk.mobile.account.AccountAddress;
import local.quietdesk.mobile.account.DeviceDetailsActivity;
import local.quietdesk.mobile.account.DeviceDirectory;
import local.quietdesk.mobile.account.DeviceRoute;
import local.quietdesk.mobile.net.LanDiscovery.DiscoveredHost;
import local.quietdesk.mobile.storage.DeviceRecord;
import local.quietdesk.mobile.storage.DeviceRecordStore;
import org.json.JSONArray;
import org.json.JSONObject;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;

/** A merged view of a directory, local records and Bonjour advertisements.
 * The filter never mutates the underlying devices or stores credentials. */
final class DeviceCatalog {
    enum Filter { ALL, ACCOUNT, SAVED, NEARBY }
    record Row(DeviceActions.Entry device, boolean online) {}

    private final Context context;
    private final DeviceDirectory directory;
    private final DeviceRecordStore store;
    private final List<DeviceRecord> saved;
    private final List<DiscoveredHost> nearby;
    private final Map<String, DiscoveredHost> visible = new HashMap<>();
    private final Map<String, DeviceRecord> byAddress = new HashMap<>();
    private final Set<String> merged = new HashSet<>();
    private final Set<String> represented = new HashSet<>();
    private final ArrayList<Row> result = new ArrayList<>();
    private final String query;
    private final Filter filter;

    DeviceCatalog(Context context, DeviceDirectory directory, DeviceRecordStore store, List<DiscoveredHost> nearby,
                  JSONObject state, String query, Filter filter) {
        this.context = context;
        this.directory = directory;
        this.store = store;
        this.nearby = nearby;
        this.query = key(query);
        this.filter = filter;
        saved = store.list();
        for (DeviceRecord record : saved) {
            if (!record.remoteDeviceId.isEmpty()) byAddress.putIfAbsent(key(record.remoteDeviceId), record);
            int id = AccountAddress.deviceId(record.address);
            if (id > 0) byAddress.putIfAbsent("qd:" + id, record);
        }
        for (DiscoveredHost h : nearby) {
            DeviceRecord match = store.matchDiscovered(h);
            if (match != null) visible.putIfAbsent(match.id, h);
        }
        if (filter != Filter.NEARBY && "loggedIn".equals(state.optString("phase"))) account(state);
        if (filter == Filter.ALL || filter == Filter.SAVED) saved();
        if (filter == Filter.ALL || filter == Filter.NEARBY) nearby();
    }

    List<Row> rows() { return result; }
    private String text(int id) { return context.getString(id); }
    private static String key(String input) {
        return input == null ? "" : input.toLowerCase(Locale.ROOT).replace(" ", "").replace("　", "").trim();
    }

    private boolean matches(String... terms) {
        if (query.isEmpty()) return true;
        for (String term : terms) if (key(term).contains(query)) return true;
        return false;
    }

    private int status(JSONObject peer) {
        return switch (peer.optString("status")) {
            case "connectable" -> peer.optBoolean("online") ? R.string.devices_online : R.string.devices_offline;
            case "offline" -> R.string.devices_offline;
            case "notSharing" -> R.string.devices_not_sharing;
            case "needsUpgrade" -> R.string.devices_upgrade;
            case "viewerOnly" -> R.string.devices_viewer;
            default -> R.string.devices_unknown;
        };
    }

    private void account(JSONObject state) {
        JSONArray live = state.optJSONArray("devices");
        if (live == null) return;
        List<JSONObject> peers = new ArrayList<>();
        for (int i = 0; i < live.length(); i++) {
            JSONObject peer = live.optJSONObject(i);
            if (peer == null || peer.optBoolean("self")) continue;
            String id = key(peer.optString("uuid"));
            if (id.isEmpty() || AccountActivity.formatDeviceId(peer.optInt("nid")).isEmpty()) continue;
            if (!peer.optString("representedBy").isEmpty()) {
                if (filter == Filter.ALL) {
                    DeviceRecord alias = byAddress.get(id);
                    if (alias != null) merged.add(alias.id);
                    represented.add(id);
                }
                continue;
            }
            peers.add(peer);
        }
        peers.sort(Comparator.<JSONObject,Boolean>comparing(p -> !directory.pinned(key(p.optString("uuid"))))
                .thenComparing(p -> !DeviceRoute.available(p)).thenComparing(p -> !p.optBoolean("online")));
        for (JSONObject peer : peers) {
            String uuid = key(peer.optString("uuid"));
            String nativeId = key(peer.optString("nativeDeviceID"));
            String number = AccountActivity.formatDeviceId(peer.optInt("nid"));
            DeviceRecord local = byAddress.get(uuid);
            if (local == null && !nativeId.isEmpty()) local = byAddress.get(nativeId);
            if (local == null) local = byAddress.get("qd:" + peer.optInt("nid"));
            if (filter == Filter.SAVED && local == null) continue;
            String name = peer.optString("name");
            String label = directory.title(uuid, local == null ? name : local.displayTitle());
            String tags = directory.details("personal", uuid);
            String platform = DeviceDetailsActivity.platform(peer);
            if (!matches(name, number, label, tags, platform, local == null ? "" : local.address,
                    local == null ? "" : local.relayEndpoint)) continue;
            if (local != null) merged.add(local.id);
            represented.add(uuid);
            if (!nativeId.isEmpty()) represented.add(nativeId);
            String title = (directory.pinned(uuid) ? "★ " : "") + (label.isEmpty() ? number : label);
            String subtitle = text(status(peer)) + " · " + number + (platform.isEmpty() ? "" : " · " + platform)
                    + (tags.isEmpty() ? "" : " · " + tags);
            result.add(new Row(new DeviceActions.Entry(title, subtitle, DeviceRoute.of(state, peer), local, null),
                    DeviceRoute.available(peer)));
        }
    }

    private void saved() {
        for (DeviceRecord record : saved) {
            if (merged.contains(record.id) || !matches(record.displayTitle(), record.address, record.relayEndpoint, record.endpointLabel())) continue;
            DiscoveredHost found = visible.get(record.id);
            String subtitle = (found != null ? text(R.string.device_lan) + " · " : "") + record.endpointLabel()
                    + (record.tcpOnly ? " · TCP" : "");
            result.add(new Row(new DeviceActions.Entry(record.displayTitle(), subtitle, null, record, found), found != null));
            merged.add(record.id);
        }
    }

    private void nearby() {
        Set<String> seen = new HashSet<>();
        for (DiscoveredHost host : nearby) {
            DeviceRecord record = store.matchDiscovered(host);
            if (!seen.add(host.key()) || !matches(host.serviceName, host.endpointLabel(), record == null ? "" : record.displayTitle())) continue;
            if (filter == Filter.ALL && (represented.contains(key(host.deviceId)) || record != null && merged.contains(record.id))) continue;
            String subtitle = text(record == null ? R.string.device_need_pair : R.string.device_lan) + " · " + host.endpointLabel();
            result.add(new Row(new DeviceActions.Entry(host.serviceName, subtitle, null, record, host), true));
        }
    }
}
