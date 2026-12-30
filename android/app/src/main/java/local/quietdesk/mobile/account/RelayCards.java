package local.quietdesk.mobile.account;

import android.widget.LinearLayout;
import java.math.BigDecimal;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.TrafficVolume;
import org.json.JSONArray;
import org.json.JSONObject;

import static local.quietdesk.mobile.account.AccountActivity.data;
import static local.quietdesk.mobile.account.AccountActivity.object;

/** Public cards consume only the sanitized catalog. A favorite is not a grant. */
final class RelayCards {
    private final MutualPage page;
    private String region;
    private boolean favorites, localExpanded;
    private int count;

    RelayCards(MutualPage page) { this.page = page; reset(); }

    void reset() {
        region = "";
        favorites = localExpanded = false;
        count = 10;
    }

    private void title(LinearLayout group, String name) {
        group.addView(page.ui.text(name, 16, page.ui.text, true));
    }

    private String labels(JSONObject node) {
        String region = node.optString("region"), carrier = node.optString("carrier");
        return region.isEmpty() || carrier.isEmpty() ? region + carrier : region + " · " + carrier;
    }

    private String signals(JSONObject node) {
        String rtt = node.isNull("rttUs") ? "—" : String.format(Locale.ROOT, "%.1f ms", node.optLong("rttUs") / 1000.0);
        return (node.optBoolean("udp") ? "TCP + UDP" : "TCP") + " · RTT " + rtt + " · " +
                page.t(R.string.hub_load) + " " + TrafficVolume.percent(node.optInt("load", -1));
    }

    private int state(String mode) {
        return switch (mode) {
            case "private" -> R.string.hub_private;
            case "ready" -> R.string.hub_ready;
            case "pending" -> R.string.hub_pending;
            case "blocked" -> R.string.hub_blocked;
            case "offline" -> R.string.hub_offline;
            case "paused" -> R.string.hub_paused;
            default -> R.string.hub_unlisted;
        };
    }

    void mine(JSONObject hub) {
        LinearLayout group = page.section(R.string.hub_mine);
        JSONArray mine = hub.optJSONArray("mine");
        boolean allowed = page.store.canChange();
        if (mine == null || mine.length() == 0) page.hint(group, page.t(R.string.hub_no_mine));
        for (int i = 0; mine != null && i < mine.length(); ++i) {
            JSONObject node = mine.optJSONObject(i);
            if (node == null) continue;
            page.divider(group);
            String name = node.optString("name"), mode = node.optString("state");
            title(group, name);
            page.hint(group, labels(node));
            page.hint(group, page.t(state(mode)));
            if (!node.optBoolean("registered")) continue;
            boolean shared = node.optBoolean("shared");
            if (node.optBoolean("checking")) page.hint(group, page.t(R.string.hub_checking));
            else if (node.optBoolean("verified")) page.hint(group, page.t(R.string.hub_verified) + " · " + signals(node));
            else page.hint(group, page.t(node.optLong("checked") > 0 ? R.string.hub_unverified : R.string.hub_unchecked));
            if (shared) page.hint(group, limits(node));
            page.toggle(group, page.t(R.string.hub_share), shared,
                    allowed && (shared || (hub.optBoolean("canShare") && !"blocked".equals(mode))), on ->
                            page.confirm(page.t(on ? R.string.hub_publish : R.string.hub_stop) + " · " + name,
                                    page.t(on ? R.string.hub_share_info : R.string.hub_stop_info),
                                    () -> page.store.change(hub, data("action", "share", "node", node.optString("id"),
                                            "revision", node.optLong("revision"), "enabled", on, "consent", on))));
            page.add(group, page.button(page.t(R.string.hub_check), false, allowed && node.optBoolean("canProbe"),
                    () -> page.store.change(hub, data("action", "check", "node", node.optString("id"),
                            "revision", node.optLong("revision")))), 6);
        }
        page.add(group, page.button(page.t(R.string.hub_manage), false, !page.store.busy,
                () -> page.open("nodes")), 12);
    }

    private static String time(int minute) {
        return String.format(Locale.ROOT, "%02d:%02d", minute / 60, minute % 60);
    }

    private String limits(JSONObject node) {
        String unlimited = page.t(R.string.hub_unlimited);
        String monthly = "0".equals(node.optString("monthly")) ? unlimited : TrafficVolume.text(node.optString("monthly"));
        String rate = "0".equals(node.optString("kbps")) ? unlimited :
                new BigDecimal(node.optString("kbps")).movePointLeft(3).stripTrailingZeros().toPlainString() + " Mbps";
        int start = node.optInt("startMinute"), end = node.optInt("endMinute");
        String hours = start == end ? page.t(R.string.hub_all_day) : time(start) + "–" + time(end) + " UTC";
        String slots = node.optLong("concurrent") > 0 ? node.optString("concurrent") : unlimited;
        return TrafficVolume.text(node.optString("committed")) + " / " + monthly + " · " + rate
                + " · " + page.t(R.string.hub_concurrency) + " " + slots + " · " + hours;
    }

    void plaza(JSONObject hub) {
        LinearLayout group = page.section(R.string.hub_plaza);
        page.add(group, page.button(page.t(R.string.hub_region) + "  ·  " +
                (region.isEmpty() ? page.t(R.string.hub_all) : region), false, true,
                () -> MutualPreferences.regions(page, hub, false, value -> {
                    region = value;
                    count = 10;
                    page.render();
                })), 12);
        page.toggle(group, page.t(R.string.hub_favorites), favorites, true, value -> {
            favorites = value;
            count = 10;
            page.render();
        });
        JSONArray rows = hub.optJSONArray("plaza");
        int found = 0;
        for (int i = 0; rows != null && i < rows.length(); ++i) {
            JSONObject node = rows.optJSONObject(i);
            if (node == null || (!region.isEmpty() && !region.equals(node.optString("region"))) ||
                    (favorites && !node.optBoolean("favorite"))) continue;
            if (++found > count) continue;
            page.divider(group);
            title(group, node.optString("nickname"));
            page.hint(group, labels(node));
            page.hint(group, signals(node));
            page.hint(group, page.t(R.string.hub_uptime) + " · " + page.t(R.string.hub_week) + " " +
                    TrafficVolume.percent(node.optInt("uptime7", -1)) + " · " + page.t(R.string.hub_month) + " " +
                    TrafficVolume.percent(node.optInt("uptime30", -1)));
            boolean saved = node.optBoolean("favorite");
            page.add(group, page.button(page.t(saved ? R.string.hub_remove : R.string.hub_add), saved,
                    page.store.canChange() && (saved || hub.optBoolean("enabled")),
                    () -> page.store.change(hub, data("action", "favorite", "node", node.optString("id"),
                            "revision", object(hub, "preferences").optLong("revision"), "enabled", !saved))), 10);
        }
        if (found == 0) page.hint(group, page.t(R.string.hub_empty));
        if (found > count) page.add(group, page.button(page.t(R.string.hub_more) + "  ·  " + count + "/" + found,
                false, true, () -> { count += 10; page.render(); }), 10);
    }

    void leaders(JSONObject hub) {
        LinearLayout group = page.section(R.string.hub_leaders);
        JSONArray rows = hub.optJSONArray("leaders");
        if (rows == null || rows.length() == 0) page.hint(group, page.t(R.string.hub_no_leaders));
        for (int i = 0; rows != null && i < rows.length(); ++i) {
            JSONObject row = rows.optJSONObject(i);
            if (row != null) page.add(group, page.ui.text((i + 1) + "   " + row.optString("alias")
                    + "   ·   " + TrafficVolume.text(row.optString("bytes")), 15, page.ui.text, false), 12);
        }
    }

    void local(JSONObject state) {
        JSONArray platform = state.optJSONArray("platformRelays");
        JSONArray exchange = object(state, "exchangeInventory").optJSONArray("nodes");
        int size = (platform == null ? 0 : platform.length()) + (exchange == null ? 0 : exchange.length());
        LinearLayout group = page.card();
        if (size == 0) {
            title(group, page.t(R.string.hub_local));
            page.hint(group, page.t(R.string.hub_local_empty));
            return;
        }
        group.addView(page.button(page.t(R.string.hub_local) + " · " + size + (localExpanded ? "  ▴" : "  ▾"),
                false, true, () -> { localExpanded = !localExpanded; page.render(); }));
        if (!localExpanded) return;
        page.hint(group, page.t(R.string.hub_local_hint));
        options(group, exchange, false, null);
        options(group, platform, true, state.optJSONArray("devices"));
    }

    private void options(LinearLayout group, JSONArray nodes, boolean platform, JSONArray devices) {
        for (int i = 0; nodes != null && i < nodes.length(); ++i) {
            JSONObject node = nodes.optJSONObject(i);
            if (node == null) continue;
            String id = node.optString("id"), name = node.optString("name");
            boolean active = platform ? node.optBoolean("enabled") : !node.optBoolean("disabled");
            page.divider(group);
            page.toggle(group, name, active, !page.store.busy, enabled -> {
                Runnable change = () -> page.store.local(id, platform, enabled);
                if (enabled) change.run();
                else page.confirm(page.t(R.string.hub_disable) + " · " + name, page.t(R.string.hub_local_hint), change);
            });
            List<String> details = new ArrayList<>();
            if (!node.optString("region").isEmpty()) details.add(node.optString("region"));
            details.add(page.t(platform || node.optBoolean("platform") ? R.string.hub_platform_quota : R.string.hub_mutual_quota));
            if (platform) {
                if (!"ready".equals(node.optString("state"))) details.add(page.t(R.string.hub_unlisted));
                if (node.optBoolean("registered")) details.add(page.t(R.string.hub_register));
                for (int d = 0; devices != null && d < devices.length(); ++d) {
                    JSONObject peer = devices.optJSONObject(d);
                    if (peer != null && !peer.optBoolean("self") && id.equals(peer.optString("relayNode")))
                        details.add(peer.optString("name"));
                }
            }
            page.hint(group, String.join(" · ", details));
        }
    }
}
