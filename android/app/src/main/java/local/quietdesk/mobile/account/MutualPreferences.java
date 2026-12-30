package local.quietdesk.mobile.account;

import android.app.AlertDialog;
import android.text.InputType;
import android.text.InputFilter;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.RadioButton;
import android.widget.RadioGroup;
import android.widget.ScrollView;
import java.util.ArrayList;
import java.util.TreeSet;
import java.util.function.Consumer;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.TrafficVolume;
import org.json.JSONArray;
import org.json.JSONObject;

import static local.quietdesk.mobile.account.AccountActivity.data;
import static local.quietdesk.mobile.account.AccountActivity.object;

final class MutualPreferences {
    private final MutualPage page;
    MutualPreferences(MutualPage page) { this.page = page; }

    void render(JSONObject hub) {
        MutualStore store = page.store;
        LinearLayout box = page.section(R.string.hub_account);
        page.hint(box, page.t(R.string.hub_summary));
        boolean consume = hub.optBoolean("consume"), allowed = store.canChange();
        if (!hub.optBoolean("enabled")) page.hint(box, page.t(R.string.hub_unavailable));
        else if (!hub.optBoolean("canConsume")) page.hint(box, page.t(R.string.hub_restricted));
        page.toggle(box, page.t(R.string.hub_consume), consume, allowed && (consume || hub.optBoolean("canConsume")),
                on -> page.confirm(page.t(on ? R.string.hub_on : R.string.hub_off),
                        page.t(on ? R.string.hub_consume_on : R.string.hub_consume_off),
                        () -> store.change(hub, data("action", "consume", "revision", hub.optLong("consumptionRevision"),
                                "enabled", on, "consent", on))));
        if (!hub.isNull("qualityFirst") && !hub.isNull("priorityRevision")) {
            page.toggle(box, page.t(R.string.hub_quality), hub.optBoolean("qualityFirst"), allowed,
                    on -> store.change(hub, data("action", "priority", "revision", hub.optLong("priorityRevision"), "enabled", on)));
            page.hint(box, page.t(R.string.hub_quality_hint));
        }
        JSONObject prefs = object(hub, "preferences");
        String region = prefs.optString("region");
        page.add(box, page.button(page.t(R.string.hub_prefer) + "   ·   " + (region.isEmpty() ? page.t(R.string.hub_auto) : region),
                false, allowed, () -> regions(page, hub, true, selected -> {
                    if (!selected.equals(region)) store.change(hub, data("action", "region", "region", selected,
                            "revision", prefs.optLong("revision")));
                })), 12);
        page.divider(box);
        box.addView(page.ui.text(page.t(R.string.hub_guard), 16, page.ui.text, true));
        boolean own = prefs.optBoolean("ownOnly");
        page.toggle(box, page.t(R.string.hub_own_only), own, allowed, on -> {
            Runnable apply = () -> guard(hub, on, prefs.optString("threshold"));
            if (on) apply.run();
            else page.confirm(page.t(R.string.hub_guard), page.t(R.string.hub_guard_info), apply);
        });
        page.hint(box, page.t(R.string.hub_guard_info));
        page.add(box, page.button(page.t(R.string.hub_threshold) + "  ·  " + TrafficVolume.text(prefs.optString("threshold")),
                false, allowed, () -> editThreshold(hub, prefs)), 10);
    }

    private void guard(JSONObject hub, boolean own, String threshold) {
        page.store.change(hub, data("action", "guard", "enabled", own, "threshold", threshold,
                "revision", object(hub, "preferences").optLong("revision")));
    }

    static void regions(MutualPage page, JSONObject hub, boolean preference, Consumer<String> choose) {
        TreeSet<String> sorted = new TreeSet<>();
        JSONArray nodes = hub.optJSONArray("plaza");
        for (int i = 0; nodes != null && i < nodes.length(); ++i) {
            JSONObject item = nodes.optJSONObject(i);
            if (item == null) continue;
            String region = item.optString("region");
            if (!region.isEmpty()) sorted.add(region);
        }
        ArrayList<String> regions = new ArrayList<>(sorted);
        regions.add(0, page.t(preference ? R.string.hub_auto : R.string.hub_all));
        page.show(page.ui.alert().setTitle(preference ? R.string.hub_prefer : R.string.hub_region)
                .setItems(regions.toArray(new String[0]), (d, which) -> {
                    if (page.store.hub == hub) choose.accept(which == 0 ? "" : regions.get(which));
                }).setNegativeButton(android.R.string.cancel, null).create());
    }

    private void editThreshold(JSONObject hub, JSONObject prefs) {
        MobileUi ui = page.ui;
        long original = Long.parseLong(prefs.optString("threshold"));
        TrafficVolume.Amount amount = TrafficVolume.edit(original);
        LinearLayout form = ui.vertical();
        form.setPadding(ui.dp(22), ui.dp(12), ui.dp(22), ui.dp(6));
        EditText input = ui.input("500", amount.value(), InputType.TYPE_CLASS_NUMBER | InputType.TYPE_NUMBER_FLAG_DECIMAL);
        input.setFilters(new InputFilter[]{new InputFilter.LengthFilter(14)});
        input.setContentDescription(page.t(R.string.hub_threshold));
        input.setSelectAllOnFocus(true);
        form.addView(input);
        RadioGroup units = new RadioGroup(page.activity);
        units.setOrientation(LinearLayout.HORIZONTAL);
        RadioButton mb = unit("MB"), gb = unit("GB");
        units.addView(mb, page.flex());
        units.addView(gb, page.flex());
        units.check((amount.gb() ? gb : mb).getId());
        form.addView(units);
        page.hint(form, page.t(R.string.hub_guard_info));
        ScrollView scroll = new ScrollView(page.activity);
        scroll.addView(form);
        AlertDialog dialog = ui.alert().setTitle(R.string.hub_threshold).setView(scroll)
                .setNegativeButton(android.R.string.cancel, null).setPositiveButton(R.string.hub_save, null).create();
        dialog.setOnShowListener(shown -> dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
            String raw = input.getText().toString();
            long value = raw.equals(amount.value()) && gb.isChecked() == amount.gb() ? original :
                    TrafficVolume.threshold(raw, gb.isChecked());
            if (value < 1) { input.setError(page.t(R.string.hub_invalid)); return; }
            dialog.dismiss();
            if (value != original) guard(hub, prefs.optBoolean("ownOnly"), Long.toString(value));
        }));
        page.show(dialog);
    }

    private RadioButton unit(String label) {
        RadioButton button = new RadioButton(page.activity);
        button.setId(android.view.View.generateViewId());
        button.setText(label);
        button.setTextColor(page.ui.text);
        button.setMinHeight(page.ui.dp(46));
        return button;
    }
}
