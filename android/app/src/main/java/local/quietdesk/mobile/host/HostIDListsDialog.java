package local.quietdesk.mobile.host;

import android.app.Activity;
import android.app.AlertDialog;
import android.text.InputType;
import android.view.KeyEvent;
import android.view.View;
import android.view.ViewGroup;
import android.view.inputmethod.InputMethodManager;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.Toast;
import java.text.DateFormat;
import java.util.Date;
import java.util.function.Consumer;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.account.AccountManager;
import local.quietdesk.mobile.account.LoginScope;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/** One window for policy, lists and visit actions. Every page has one return target. */
final class HostIDListsDialog {
    private static final String[] MODES = {"none", "blacklist", "whitelist"};
    private static final int[] MODE_LABELS = {R.string.roster_none, R.string.roster_deny_only, R.string.roster_allow_only};
    private static final String[] REPORT_REASONS = {"spam", "harassment", "fraud", "other"};
    private static final int[] REPORT_LABELS = {R.string.roster_spam, R.string.roster_harassment,
            R.string.roster_fraud, R.string.roster_other};

    private final Activity activity;
    private final MobileUi ui;
    private final AccountManager account;
    private final LoginScope owner;
    private final AlertDialog dialog;
    private final ScrollView scroll;
    private final LinearLayout content;
    private boolean closed, busy;
    private Runnable back, restore;
    private JSONObject lists;

    HostIDListsDialog(Activity activity, MobileUi ui, AccountManager account) {
        this.activity = activity;
        this.ui = ui;
        this.account = account;
        owner = LoginScope.from(account.state());
        content = ui.vertical();
        content.setPadding(ui.dp(20), ui.dp(6), ui.dp(20), ui.dp(15));
        scroll = new ScrollView(activity);
        scroll.addView(content);
        dialog = ui.alert().setTitle(R.string.roster_title).setView(scroll)
                .setNegativeButton(R.string.roster_done, null).create();
        dialog.setOnKeyListener((d, key, event) -> {
            if (key != KeyEvent.KEYCODE_BACK) return false;
            if (event.getAction() == KeyEvent.ACTION_UP) previous();
            return true;
        });
        dialog.setOnDismissListener(d -> {
            boolean resume = currentMember();
            closed = true;
            if (resume && restore != null) restore.run();
        });
    }

    boolean currentMember() {
        return !closed && owner != null && !activity.isDestroyed() && !activity.isFinishing()
                && owner.equals(LoginScope.from(account.state())) && account.state().optJSONObject("idConnect") != null;
    }

    void close() {
        closed = true;
        dialog.dismiss();
    }

    void open(Runnable whenDone) {
        if (!currentMember()) return;
        restore = whenDone;
        page(t(R.string.roster_title), null);
        row(t(R.string.hub_refresh), () -> perform("idconnect.lists", new JSONObject(), this::overview));
        perform("idconnect.lists", new JSONObject(), this::overview);
    }

    void openVisit(String session, String name, Runnable blocked, Runnable whenDone) {
        if (!currentMember() || !validSession(session)) return;
        restore = whenDone;
        actions(session, name, blocked);
    }

    private void previous() {
        if (busy) return;
        if (back == null) dialog.dismiss();
        else back.run();
    }

    private void page(String title, Runnable parent) {
        if (!currentMember()) { close(); return; }
        back = parent;
        InputMethodManager keyboard = activity.getSystemService(InputMethodManager.class);
        if (keyboard != null) keyboard.hideSoftInputFromWindow(scroll.getWindowToken(), 0);
        content.removeAllViews();
        scroll.scrollTo(0, 0);
        dialog.setTitle(title);
        if (!dialog.isShowing()) dialog.show();
        Button previous = dialog.getButton(AlertDialog.BUTTON_NEGATIVE);
        previous.setText(parent == null ? R.string.roster_done : R.string.roster_back);
        previous.setOnClickListener(v -> previous());
    }

    private void perform(String operation, JSONObject params, Consumer<JSONObject> success) {
        if (busy || !currentMember()) return;
        busy = true;
        dialog.setCanceledOnTouchOutside(false);
        account.call(operation, params, (reply, error) -> {
            busy = false;
            dialog.setCanceledOnTouchOutside(true);
            if (!currentMember() || !dialog.isShowing()) return;
            if (!error.isEmpty()) message(error);
            else if (reply != null) success.accept(reply);
        });
    }

    private void overview(JSONObject value) {
        lists = value;
        page(t(R.string.roster_title), null);
        int mode = java.util.Arrays.asList(MODES).indexOf(lists.optString("mode"));
        row(t(R.string.roster_mode) + " · " + (mode >= 0 ? t(MODE_LABELS[mode]) : "—"), () -> {
            page(t(R.string.roster_mode), () -> overview(lists));
            for (int i = 0; i < MODES.length; i++) {
                int selected = i;
                Button item = row(t(MODE_LABELS[i]), () ->
                        perform("idconnect.list.mode", json("mode", MODES[selected]), this::overview));
                if (i == mode) {
                    item.setSelected(true);
                    item.setCompoundDrawablesRelativeWithIntrinsicBounds(null, null, ui.icon(MobileUi.Icon.CHECK, 20, ui.brand), null);
                }
            }
        });
        for (String list : new String[]{"blacklist", "whitelist"}) {
            row(listName(list) + " · " + length(lists.optJSONArray(list)), () -> entries(list));
        }
        row(t(R.string.roster_recent), () -> visits(null));
    }

    private String listName(String list) {
        return t("blacklist".equals(list) ? R.string.roster_deny : R.string.roster_allow);
    }

    private void entries(String list) {
        page(listName(list), () -> overview(lists));
        row(t(R.string.roster_add_device), () -> add(list, "device"));
        row(t(R.string.roster_add_account), () -> add(list, "account"));
        row(t(R.string.roster_from_visit), () -> visits(list));
        JSONArray rows = lists.optJSONArray(list);
        if (length(rows) == 0) info(t(R.string.roster_empty));
        for (int i = 0; i < length(rows); i++) {
            JSONObject entry = rows.optJSONObject(i);
            if (entry == null) continue;
            String kind = entry.optString("kind"), label = entry.optString("label");
            String id = "account".equals(kind) ? t(R.string.roster_account) + " " + entry.optString("accountID")
                    : t(R.string.roster_device) + " " + grouped(entry.optLong("deviceID"));
            String description = (label.isEmpty() ? id : label + " · " + id) + "\n"
                    + activity.getString(R.string.roster_date, date(entry.optLong("addedAt")));
            info(description);
            row(t(R.string.roster_delete), () -> {
                page(t(R.string.roster_remove), () -> entries(list));
                info(description);
                row(t(R.string.roster_delete), () -> update(list, "remove", target(list, kind, entry, ""))).setTextColor(ui.danger);
            }).setContentDescription(t(R.string.roster_delete) + " " + id);
        }
    }

    private void update(String list, String method, JSONObject target) {
        perform("idconnect.list." + method, target, reply -> {
            lists = reply;
            entries(list);
        });
    }

    private void add(String list, String kind) {
        boolean device = "device".equals(kind);
        page(t(device ? R.string.roster_add_device : R.string.roster_add_account), () -> entries(list));
        var identifier = ui.input(t(device ? R.string.roster_device_input : R.string.roster_account_input), "",
                InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        var label = ui.input(t(R.string.roster_memo), "", InputType.TYPE_CLASS_TEXT);
        add(identifier);
        add(label);
        row(t(R.string.roster_add), () -> {
            String id = identifier.getText().toString().trim();
            if (device) id = id.replace(" ", "").replace("-", "");
            if (!(device ? id.matches("[1-9][0-9]{8}") : id.matches("[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"))) {
                identifier.setError(t(device ? R.string.roster_invalid_device : R.string.roster_invalid_account));
                return;
            }
            JSONObject entry = device ? json("deviceID", Long.parseLong(id)) :
                    json("accountID", id.toLowerCase(java.util.Locale.ROOT));
            update(list, "add", target(list, kind, entry, label.getText().toString().trim()));
        });
    }

    private void visits(String list) {
        page(t(R.string.roster_recent), () -> { if (list == null) overview(lists); else entries(list); });
        JSONObject status = account.state().optJSONObject("idConnect");
        JSONArray visits = status == null ? null : status.optJSONArray("recentVisitors");
        for (int i = 0; i < length(visits); i++) {
            JSONObject visit = visits.optJSONObject(i);
            if (visit == null || !validSession(visit.optString("id"))) continue;
            String name = visit.optString("deviceName");
            String identity = name + " · " + visit.optString("accountName") + " · " + grouped(visit.optLong("deviceID"));
            row(identity + "\n" + date(visit.optLong("at")) + " · " + outcome(visit.optString("result")), () -> {
                if (list == null) { actions(visit.optString("id"), name, null); return; }
                page(t(R.string.roster_identity), () -> visits(list));
                info(identity);
                row(t(R.string.roster_device), () -> update(list, "add", target(list, "device", visit, name)));
                row(t(R.string.roster_account), () -> update(list, "add", target(list, "account", visit, visit.optString("accountName"))));
            });
        }
        if (content.getChildCount() == 0) info(t(R.string.roster_no_visitors));
    }

    private void actions(String session, String name, Runnable blocked) {
        page(name, blocked == null ? () -> visits(null) : null);
        JSONObject server = account.state().optJSONObject("server");
        JSONObject flags = server == null ? null : server.optJSONObject("features");
        String block = t(blocked == null ? R.string.roster_block : R.string.roster_block_now);
        row(block, () -> {
            page(block, () -> actions(session, name, blocked));
            info(name + "\n" + t(R.string.roster_block_detail));
            row(block, () -> perform("idconnect.list.blockVisit", json("id", session), result -> {
                lists = result;
                message(t(R.string.roster_blocked));
                if (blocked != null) { close(); blocked.run(); }
                else visits(null);
            })).setTextColor(ui.danger);
        });
        if (flags != null && flags.optBoolean("reports"))
            row(t(R.string.roster_report), () -> reasons(session, name, blocked));
    }

    private void reasons(String session, String name, Runnable blocked) {
        page(t(R.string.roster_report_reason), () -> actions(session, name, blocked));
        for (int i = 0; i < REPORT_LABELS.length; ++i) {
            int selected = i;
            String reason = t(REPORT_LABELS[i]);
            row(reason, () -> {
                page(t(R.string.roster_report_review), () -> reasons(session, name, blocked));
                info(activity.getString(R.string.roster_report_body, name, reason));
                row(t(R.string.roster_submit), () -> perform("report.submit",
                        json("session", session, "reason", REPORT_REASONS[selected]), result -> {
                            message(t(R.string.roster_submitted));
                            if (blocked != null) dialog.dismiss();
                            else visits(null);
                        }));
            });
        }
    }

    private String t(int id) { return activity.getString(id); }

    private void info(String value) { add(ui.text(value, 14, ui.muted, false)); }

    private void add(View item) {
        var layout = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        layout.topMargin = ui.dp(9);
        content.addView(item, layout);
    }

    private Button row(String label, Runnable action) {
        Button button = ui.button(label, false);
        button.setSingleLine(false);
        button.setGravity(android.view.Gravity.START | android.view.Gravity.CENTER_VERTICAL);
        button.setOnClickListener(view -> { if (!busy && currentMember()) action.run(); });
        add(button);
        return button;
    }

    private String outcome(String value) {
        return t(switch (value) {
            case "pending" -> R.string.roster_pending;
            case "blocked" -> R.string.roster_list_denied;
            case "locked" -> R.string.roster_locked;
            case "bad_secret" -> R.string.roster_invalid;
            case "approved" -> R.string.roster_approved;
            case "denied" -> R.string.roster_denied;
            case "expired" -> R.string.roster_expired;
            default -> R.string.roster_ended;
        });
    }

    private void message(String text) { Toast.makeText(activity, text, Toast.LENGTH_LONG).show(); }
    static boolean validSession(String session) { return session.matches("s_[A-Za-z0-9_-]{22}"); }

    private static int length(JSONArray values) { return values == null ? 0 : values.length(); }

    private static String grouped(long nid) {
        return String.format(java.util.Locale.ROOT, "%03d %03d %03d", nid / 1000000, nid / 1000 % 1000, nid % 1000);
    }

    private static String date(long at) { return DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.SHORT).format(new Date(at * 1000)); }

    static String restriction(Activity activity, JSONObject state, String field, String value) {
        JSONArray restrictions = state.optJSONArray("restrictions");
        for (int i = 0; i < length(restrictions); i++) {
            JSONObject entry = restrictions.optJSONObject(i);
            if (entry != null && field.equals(entry.optString("field")) && value.equals(entry.optString("value"))) {
                return entry.optString("reason", activity.getString(R.string.host_policy_disabled));
            }
        }
        return "";
    }

    private static JSONObject target(String list, String kind, JSONObject entry, String label) {
        JSONObject result = "account".equals(kind) ?
                json("list", list, "kind", kind, "accountID", entry.optString("accountID")) :
                json("list", list, "kind", kind, "deviceID", entry.optLong("deviceID"));
        return label.isEmpty() ? result : join(result, "label", label);
    }

    private static JSONObject json(Object... fields) {
        JSONObject result = new JSONObject();
        for (int i = 0; i < fields.length; i += 2) join(result, (String) fields[i], fields[i + 1]);
        return result;
    }

    private static JSONObject join(JSONObject result, String key, Object value) {
        try { return result.put(key, value); }
        catch (JSONException impossible) { throw new IllegalArgumentException(impossible); }
    }
}
