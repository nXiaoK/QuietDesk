package local.quietdesk.mobile.session;

import android.widget.LinearLayout;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.UUID;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.TrafficVolume;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/** The core owns switching. Confirm the price from this exact menu, never a later refresh. */
final class SessionRelays {
    private record Option(String key, String name, String region, int billing, long bytes,
                          boolean favorite, boolean preferred, boolean current) {}
    private record Menu(String scope, String phase, List<Option> options) {
        boolean waiting() { return phase.equals("loading") || phase.equals("preparing"); }
        boolean interactive() { return phase.equals("ready") || phase.equals("failed"); }
    }

    private final SessionActivity host;
    private Menu menu;
    private Option selected;
    private boolean sent;

    SessionRelays(SessionActivity host) { this.host = host; }
    boolean available() { return menu != null && host.peer.accountViewer && host.peer.connected; }

    private static Menu parse(JSONObject data) {
        if (data == null) return null;
        try {
            String scope = data.getString("scope");
            if (!UUID.fromString(scope).toString().equals(scope) || UUID.fromString(scope).equals(new UUID(0, 0))) return null;
            String phase = data.getString("phase");
            if (!phase.matches("idle|loading|ready|preparing|switching|failed")) return null;
            JSONArray nodes = data.getJSONArray("nodes");
            if (nodes.length() > 64) return null;
            var keys = new HashSet<String>();
            var options = new ArrayList<Option>();
            int current = 0;
            for (int i = 0; i < nodes.length(); i++) {
                JSONObject n = nodes.getJSONObject(i);
                String key = n.getString("key"), name = n.getString("name"), region = n.getString("region");
                if (!key.matches("(exchange/)?r[a-z0-9]{1,15}") || !keys.add(key) ||
                        !validLabel(name) || !validLabel(region)) return null;
                int billing = switch (n.getString("billing")) {
                    case "owned" -> R.string.op_route_owned;
                    case "platform" -> R.string.op_route_platform;
                    case "standard" -> R.string.op_route_standard;
                    case "mutual" -> R.string.op_route_mutual;
                    default -> 0;
                };
                if (billing == 0 || key.startsWith("exchange/") == (billing == R.string.op_route_standard)) return null;
                long bytes = 0;
                if (billing == R.string.op_route_mutual) {
                    if (!(n.opt("available") instanceof String raw) || !raw.matches("[0-9]{1,19}")) return null;
                    bytes = Long.parseLong(raw);
                } else if (!n.isNull("available")) return null;
                boolean active = n.getBoolean("current");
                if (active && ++current > 1) return null;
                options.add(new Option(key, name, region, billing, bytes, n.getBoolean("favorite"),
                        n.getBoolean("preferred"), active));
            }
            return new Menu(scope, phase, options);
        } catch (IllegalArgumentException | JSONException invalid) { return null; }
    }

    private static boolean validLabel(String value) {
        return value.length() <= 512 && !value.matches("(?s).*[\\p{Cc}\\u2028-\\u202e\\u2066-\\u2069].*");
    }

    void reset() { menu = null; selected = null; sent = false; }

    void receive(JSONObject data) {
        reset();
        if (host.peer.accountViewer && host.peer.connected) menu = parse(data);
        var page = host.panel.operationsPage;
        if (page == SessionOperations.OperationsPage.RELAYS && menu == null) host.panel.backOperationsPage();
        else if (page == SessionOperations.OperationsPage.ROOT || page == SessionOperations.OperationsPage.RELAYS
                || page == SessionOperations.OperationsPage.CONNECTION) host.panel.refreshOperationsPage(true);
    }

    void open() {
        if (!available()) return;
        host.panel.openOperationsPage(SessionOperations.OperationsPage.RELAYS);
        if (!menu.waiting() && !menu.phase.equals("switching")) send(menu, "refresh");
    }

    private void send(Menu expected, Object command) {
        if (!available() || expected != menu || sent) return;
        sent = host.engine.relayCommand(menu.scope, command);
        selected = null;
        if (!sent) host.scene.showTransientMessage(host.getString(R.string.op_route_failed), SessionPalette.LABEL, 3500);
        host.panel.refreshOperationsPage(true);
    }

    void cancelPending() {
        if (menu != null && (sent || menu.waiting())) host.engine.relayCommand(menu.scope, "cancel");
        selected = null;
        sent = false;
    }

    private String text(int id) { return host.getString(id); }

    private String name(Option node) {
        String label = node.name.isEmpty() ? node.key.substring(node.key.indexOf('/') + 1) : node.name;
        return node.current ? text(R.string.op_route_current) + " · " + label : label;
    }

    private String detail(Option node) {
        List<String> parts = new ArrayList<>();
        if (!node.region.isEmpty()) parts.add(node.region);
        parts.add(node.billing == R.string.op_route_mutual ? host.getString(node.billing, TrafficVolume.text(node.bytes)) : text(node.billing));
        if (node.favorite) parts.add(text(R.string.op_route_star));
        if (node.preferred) parts.add(text(R.string.op_route_preferred));
        return String.join(" · ", parts);
    }

    private void row(LinearLayout card, int title, Runnable action) {
        SessionWidgets.addRow(card, SessionWidgets.row(host, 0, text(title), null, false, action));
    }

    void render() {
        if (!available()) return;
        Menu shown = menu;
        boolean busy = sent || shown.waiting() || shown.phase.equals("switching");
        LinearLayout card = SessionWidgets.card(host);
        host.panel.addBlock(card);
        if (selected != null) {
            Option pick = selected;
            SessionWidgets.addRow(card, SessionWidgets.row(host, 0, name(pick), detail(pick), false, null));
            row(card, R.string.op_route_explain, null);
            row(card, R.string.op_route_confirm, () -> {
                if (pick != selected || menu != shown) return;
                try { send(shown, new JSONObject().put("select", pick.key)); }
                catch (JSONException invalid) { cancelPending(); }
            });
            row(card, R.string.cancel, () -> { selected = null; host.panel.refreshOperationsPage(false); });
            return;
        }
        if (shown.phase.equals("switching")) {
            row(card, R.string.op_route_changing, null);
        } else if (busy) {
            row(card, shown.phase.equals("preparing") ? R.string.op_route_preparing : R.string.hub_loading, null);
            row(card, R.string.cancel, () -> {
                if (shown == menu) { cancelPending(); host.panel.backOperationsPage(); }
            });
        } else {
            if (shown.phase.equals("failed")) row(card, R.string.op_route_failed, null);
            else if (shown.phase.equals("ready") && shown.options.stream().allMatch(Option::current))
                row(card, R.string.op_route_zero, null);
            row(card, R.string.hub_refresh, () -> send(shown, "refresh"));
        }
        if (shown.options.isEmpty()) return;
        LinearLayout candidates = SessionWidgets.card(host);
        for (Option node : shown.options) {
            boolean enabled = !busy && shown.interactive() && !node.current;
            var view = SessionWidgets.row(host, 0, name(node), detail(node), enabled, enabled ? () -> {
                if (menu != shown || sent || selected != null) return;
                selected = node;
                host.panel.refreshOperationsPage(false);
            } : null);
            view.setTag("relay-choice-" + node.key);
            view.setSelected(node.current);
            view.setEnabled(enabled);
            SessionWidgets.addRow(candidates, view);
        }
        host.panel.addBlock(candidates);
    }
}
