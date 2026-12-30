package local.quietdesk.mobile.account;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.Intent;
import android.graphics.Color;
import android.net.Uri;
import android.view.Gravity;
import android.view.View;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.Switch;
import android.widget.TextView;
import android.widget.Toast;
import java.text.DateFormat;
import java.util.Date;
import java.util.function.Consumer;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.TrafficVolume;
import local.quietdesk.mobile.storage.SecureCredentialStore;
import org.json.JSONObject;

import static android.view.ViewGroup.LayoutParams.MATCH_PARENT;
import static android.view.ViewGroup.LayoutParams.WRAP_CONTENT;

/** Native in-place workspace. The outer Activity owns scrolling and navigation. */
public final class MutualPage {
    final Activity activity;
    final MobileUi ui;
    final MutualStore store;
    private final LinearLayout body;
    private final RelayCards relays;
    private final MutualPreferences strategy;
    private AlertDialog prompt;
    private boolean relayProxy;

    public MutualPage(Activity activity, MobileUi ui, LinearLayout content) {
        this(activity, ui, content, AccountManager.get(activity)::state, AccountManager.get(activity)::call);
        relayProxy = new SecureCredentialStore(activity).hasOutboundProxy("relay");
    }

    MutualPage(Activity activity, MobileUi ui, LinearLayout content,
               java.util.function.Supplier<JSONObject> state, MutualStore.Sender sender) {
        this.activity = activity;
        this.ui = ui;
        body = ui.vertical();
        content.addView(body);
        relays = new RelayCards(this);
        strategy = new MutualPreferences(this);
        store = new MutualStore(state, sender, this::render, this::reset);
    }

    public void start() { store.start(); }
    public void stop() { store.stop(); }
    public void changed(JSONObject state) { store.sync(state); }

    private void reset() {
        if (prompt != null) prompt.dismiss();
        prompt = null;
        relays.reset();
        body.removeAllViews();
    }

    void render() {
        if (activity.isDestroyed() || activity.isFinishing()) return;
        body.removeAllViews();
        LinearLayout heading = ui.horizontal();
        heading.addView(ui.text(t(R.string.hub_title), 26, ui.text, true), flex());
        if (store.signedIn()) {
            View refresh = ui.iconButton(MobileUi.Icon.UPDATE, t(R.string.hub_refresh));
            refresh.setOnClickListener(v -> store.refresh());
            refresh.setEnabled(!store.busy);
            heading.addView(refresh, new LinearLayout.LayoutParams(ui.dp(48), ui.dp(48)));
        }
        add(body, heading, 6);
        if (!store.signedIn()) {
            LinearLayout invitation = card();
            hint(invitation, t(R.string.hub_guest));
            add(invitation, button(t(R.string.hub_login), true, true,
                    () -> activity.startActivity(new Intent(activity, AccountActivity.class))), 16);
            return;
        }
        if (store.busy) add(body, ui.text(t(R.string.hub_loading), 13, ui.brand, false), 4);
        if (store.failed) {
            TextView error = ui.text(t(R.string.hub_failed), 14, ui.danger, false);
            error.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
            add(body, error, 8);
            add(body, button(t(R.string.hub_refresh), false, true, store::refresh), 8);
        }
        JSONObject hub = store.hub;
        JSONObject inventory = store.snapshot().optJSONObject("exchangeInventory");
        if (hub != null) {
            balances(hub, true);
            strategy.render(hub);
            relays.mine(hub);
            relays.plaza(hub);
            relays.leaders(hub);
        } else if (inventory != null) {
            balances(inventory, false);
        }
        if (relayProxy) hint(body, t(R.string.hub_proxy));
        relays.local(store.snapshot());
    }

    private void balances(JSONObject data, boolean live) {
        LinearLayout summary = card();
        summary.setBackground(ui.background(ui.tint, 20, Color.TRANSPARENT));
        summary.addView(ui.text(t(R.string.hub_available), 14, ui.brand, true));
        add(summary, ui.text(TrafficVolume.text(data.optString("available")), 30, ui.text, true), 2);
        hint(summary, t(R.string.hub_held) + "  " + TrafficVolume.text(data.optString("held")));
        if (live) {
            LinearLayout day = ui.horizontal();
            day.addView(amount(R.string.hub_earned, data.optString("earned")), flex());
            day.addView(amount(R.string.hub_spent, data.optString("spent")), flex());
            add(summary, day, 17);
            String platform = !data.optBoolean("platformReported") ? t(R.string.hub_unknown)
                    : "0".equals(data.optString("platformDaily")) ? t(R.string.hub_unlimited)
                    : TrafficVolume.text(data.optString("platformRemaining")) + " / " + TrafficVolume.text(data.optString("platformDaily"));
            add(summary, ui.text(t(R.string.hub_platform), 13, ui.muted, false), 14);
            add(summary, ui.text(platform, 17, ui.text, true), 3);
        } else {
            hint(summary, t(R.string.hub_cached));
        }
        long seconds = data.optLong("updated");
        if (seconds > 0 && seconds <= Long.MAX_VALUE / 1000) {
            String when = DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.SHORT).format(new Date(seconds * 1000));
            hint(summary, t(R.string.hub_updated) + "  " + when);
        }
        add(summary, button(t(R.string.hub_ledger), false, !store.busy, () -> open("billing")), 12);
    }

    private LinearLayout amount(int label, String raw) {
        LinearLayout column = ui.vertical();
        column.addView(ui.text(t(label) + " · UTC", 13, ui.muted, false));
        add(column, ui.text(TrafficVolume.text(raw), 17, ui.text, true), 4);
        return column;
    }

    void open(String section) {
        store.open(section, url -> {
            try { activity.startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse(url))); }
            catch (RuntimeException error) { Toast.makeText(activity, R.string.hub_no_web, Toast.LENGTH_LONG).show(); }
        });
    }

    void show(AlertDialog next) {
        if (prompt != null) prompt.dismiss();
        prompt = next;
        next.setOnDismissListener(dialog -> { if (next == prompt) prompt = null; });
        next.show();
    }

    void confirm(String title, String info, Runnable proceed) {
        show(ui.alert().setTitle(title).setMessage(info)
                .setNegativeButton(android.R.string.cancel, null)
                .setPositiveButton(R.string.hub_confirm, (d, w) -> proceed.run()).create());
    }

    String t(int name) { return activity.getString(name); }
    LinearLayout.LayoutParams flex() { return new LinearLayout.LayoutParams(0, WRAP_CONTENT, 1f); }

    void add(LinearLayout parent, View child, int gap) {
        LinearLayout.LayoutParams layout = new LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT);
        layout.topMargin = ui.dp(gap);
        parent.addView(child, layout);
    }

    void hint(LinearLayout parent, String message) {
        if (!message.isEmpty()) add(parent, ui.text(message, 13, ui.muted, false), 6);
    }

    LinearLayout card() {
        LinearLayout card = ui.vertical();
        card.setBackground(ui.background(ui.surface, 18, ui.line));
        card.setPadding(ui.dp(16), ui.dp(16), ui.dp(16), ui.dp(16));
        add(body, card, 12);
        return card;
    }

    LinearLayout section(int name) {
        LinearLayout group = card();
        group.addView(ui.text(t(name), 18, ui.text, true));
        return group;
    }

    void divider(LinearLayout card) {
        View rule = new View(activity);
        rule.setBackgroundColor(ui.line);
        LinearLayout.LayoutParams layout = new LinearLayout.LayoutParams(MATCH_PARENT, ui.dp(1));
        layout.topMargin = layout.bottomMargin = ui.dp(13);
        card.addView(rule, layout);
    }

    Button button(String label, boolean primary, boolean allowed, Runnable action) {
        Button result = ui.button(label, primary);
        result.setEnabled(allowed);
        result.setAlpha(allowed ? 1f : .55f);
        result.setOnClickListener(v -> action.run());
        return result;
    }

    // Switch exposes the real value to accessibility; activation only requests
    // the change. The state moves when the server acknowledges it.
    void toggle(LinearLayout parent, String label, boolean value, boolean enabled, Consumer<Boolean> change) {
        Switch control = new Switch(activity) {
            @Override public void toggle() { if (isEnabled()) change.accept(!isChecked()); }
        };
        control.setText(label);
        control.setTextSize(15);
        control.setTextColor(enabled ? ui.text : ui.muted);
        control.setMinHeight(ui.dp(48));
        control.setSwitchPadding(ui.dp(10));
        control.setGravity(Gravity.CENTER_VERTICAL);
        control.setChecked(value);
        control.setEnabled(enabled);
        control.setOnClickListener(v -> {});
        // Dragging a platform Switch changes its value outside toggle().
        control.setOnCheckedChangeListener((button, checked) -> {
            if (checked != value) {
                button.setChecked(value);
                if (enabled) change.accept(checked);
            }
        });
        add(parent, control, 4);
    }
}
