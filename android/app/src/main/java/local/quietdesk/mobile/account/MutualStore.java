package local.quietdesk.mobile.account;

import java.util.Objects;
import java.util.function.Consumer;
import java.util.function.Supplier;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import static local.quietdesk.mobile.account.AccountActivity.data;
import static local.quietdesk.mobile.account.AccountActivity.object;

/** One request at a time. No optimistic updates for usage or consent. */
final class MutualStore {
    interface Sender { void call(String operation, JSONObject params, AccountManager.Completion callback); }

    private final Supplier<JSONObject> state;
    private final Sender sender;
    private final Runnable changed;
    private final Runnable reset;
    private boolean active;
    private long generation;
    private LoginScope owner;
    private String localFingerprint = "";
    JSONObject hub;
    boolean busy, failed;
    private boolean needsRefresh;

    MutualStore(Supplier<JSONObject> state, Sender sender, Runnable changed, Runnable reset) {
        this.state = state;
        this.sender = sender;
        this.changed = changed;
        this.reset = reset;
    }

    void start() {
        if (active) return;
        active = true;
        sync(state.get());
        if (owner == null) changed.run();
    }

    void stop() {
        active = false;
        clear();
    }

    private void clear() {
        ++generation;
        owner = null;
        hub = null;
        busy = failed = needsRefresh = false;
        localFingerprint = "";
        reset.run();
    }

    boolean signedIn() { return owner != null; }
    boolean canChange() { return current() && !busy && !needsRefresh && hub != null; }
    JSONObject snapshot() { return state.get(); }

    private boolean current() {
        return active && owner != null && owner.equals(LoginScope.from(state.get()));
    }

    void sync(JSONObject snapshot) {
        if (!active) return;
        LoginScope next = LoginScope.from(snapshot);
        String inventory = object(snapshot, "exchangeInventory").optString("nodes") + "|" + snapshot.optString("platformRelays");
        if (!Objects.equals(owner, next)) {
            clear();
            owner = next;
            localFingerprint = inventory;
            if (owner != null) refresh();
            else changed.run();
        } else if (!localFingerprint.equals(inventory)) {
            localFingerprint = inventory;
            changed.run();
        }
    }

    void refresh() {
        issue("account.relayHub", data("action", "read"), this::accept);
    }

    private void accept(JSONObject value) {
        // The Go kernel validates ranges, identity and public labels.
        if (value.optLong("updated", 0) <= 0 || value.optJSONObject("preferences") == null ||
                value.optJSONArray("mine") == null || value.optJSONArray("plaza") == null || value.optJSONArray("leaders") == null) {
            failed = true;
            return;
        }
        hub = value;
    }

    void change(JSONObject displayed, JSONObject request) {
        if (displayed != hub || !canChange()) return;
        issue("account.relayHub", request, this::accept);
    }

    void open(String section, Consumer<String> open) {
        issue("account.webLink", data("section", section), result -> {
            String link = result.optString("url");
            if (LoginScope.validLink(state.get(), link, section)) open.accept(link);
            else failed = true;
        });
    }

    void local(String id, boolean platform, boolean enabled) {
        if (!current() || busy) return;
        JSONObject current = snapshot();
        JSONArray nodes = platform ? current.optJSONArray("platformRelays") :
                object(current, "exchangeInventory").optJSONArray("nodes");
        for (int i = 0; nodes != null && i < nodes.length(); i++) {
            JSONObject node = nodes.optJSONObject(i);
            if (node == null || !id.equals(node.optString("id"))) continue;
            boolean allowed = platform ? node.optBoolean("enabled") : !node.optBoolean("disabled");
            if (allowed != enabled) {
                issue(platform ? "account.platformRelay.setEnabled" : "relay.exchange.setEnabled",
                        data("node", id, "enabled", enabled), reply -> {});
                return;
            }
        }
        sync(current);
    }

    private void issue(String method, JSONObject params, Consumer<JSONObject> done) {
        if (!current() || busy) return;
        long request = ++generation;
        try { params.put("scope", owner.scope()); }
        catch (JSONException invalid) { throw new IllegalArgumentException(invalid); }
        busy = true;
        failed = false;
        changed.run();
        sender.call(method, params, (value, error) -> {
            if (generation != request || !active) return;
            if (!current()) { sync(state.get()); return; }
            busy = false;
            failed = !error.isEmpty() || value == null;
            if (!failed) done.accept(value);
            if ("account.relayHub".equals(method)) needsRefresh = failed;
            failed |= needsRefresh;
            changed.run();
        });
    }
}
