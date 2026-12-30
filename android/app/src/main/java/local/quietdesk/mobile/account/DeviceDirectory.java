package local.quietdesk.mobile.account;

import static local.quietdesk.mobile.account.AccountActivity.data;
import static local.quietdesk.mobile.account.AccountActivity.object;

import android.app.Activity;
import android.os.Handler;
import android.os.Looper;
import android.text.InputType;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.LinearLayout;
import java.util.ArrayList;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.UUID;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.R;
import org.json.JSONArray;
import org.json.JSONObject;

public final class DeviceDirectory {
    private final Activity activity;
    private final AccountManager account;
    private final Runnable changed;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final Runnable pull = () -> request("sync");
    private JSONObject view = new JSONObject();
    private String membership = "";
    private int generation;
    private long epoch;
    private boolean active;
    private boolean busy;
    private boolean online;
    private boolean supported;
    private String issue = "";
    private boolean editing;

    public DeviceDirectory(Activity activity, Runnable changed) {
        this.activity = activity;
        this.account = AccountManager.get(activity);
        this.changed = changed;
    }

    public void stop() {
        active = false;
        generation++;
        busy = false;
        editing = false;
        view = new JSONObject();
        main.removeCallbacks(pull);
    }

    public void reconcile(JSONObject state) {
        active = true;
        JSONObject server = object(state, "server");
        boolean feature = object(server, "features").optBoolean("addressBook");
        String member = "loggedIn".equals(state.optString("phase")) && feature
                ? server.optString("url") + "|" + object(state, "account").optString("id") + "|" + object(state, "device").optString("uuid") : "";
        epoch = state.optLong("directoryEpoch");
        member = member.isEmpty() ? "" : member + "|" + epoch;
        boolean reachable = server.optBoolean("reachable");
        if (!member.equals(membership)) {
            generation++;
            view = new JSONObject();
            issue = "";
            busy = false;
            editing = false;
            supported = !member.isEmpty();
            membership = member;
            main.removeCallbacks(pull);
        }
        boolean reconnected = reachable && !online;
        online = reachable;
        if (supported && !busy && (!main.hasCallbacks(pull) || reconnected)) {
            main.removeCallbacks(pull);
            request(online ? "sync" : "read");
        }
    }

    private void request(String operation) {
        if (!active || !supported || busy) return;
        busy = true;
        int requested = generation;
        account.call("directory.book." + operation, data("epoch", epoch), (result, error) -> {
            if (!active || requested != generation) return;
            busy = false;
            if (result != null) view = result;
            issue = error.isEmpty() ? view.optString("issue") : error;
            changed.run();
            main.removeCallbacks(pull);
            if (online) main.postDelayed(pull, 15000);
        });
    }

    public boolean available() { return !token().isEmpty(); }
    public String issue() { return issue; }
    private String token() { return view.optString("token"); }
    private JSONObject entries() { return object(view, "entries"); }
    private JSONObject entry(String kind, String id) { return object(entries(), kind + ":" + id); }
    private JSONObject draft(String kind, String id) { return object(object(view, "drafts"), kind + ":" + id); }
    private JSONObject value(String kind, String id) {
        JSONObject entry = entry(kind, id);
        return entry.optBoolean("deleted") ? new JSONObject() : object(entry, "value");
    }

    public boolean pinned(String id) { return value("personal", id).optBoolean("pinned"); }
    public String title(String id, String fallback) {
        String alias = value("personal", id).optString("alias");
        return alias.isEmpty() ? fallback : alias;
    }

    public String details(String kind, String id) {
        List<String> parts = new ArrayList<>();
        JSONObject value = value(kind, id);
        String group = value("group", value.optString("groupID")).optString("name");
        if (kind.equals("machine") && !value.optString("alias").isEmpty()) parts.add(value.optString("alias"));
        if (!group.isEmpty()) parts.add(group);
        parts.addAll(tags(value));
        JSONObject pending = draft(kind, id);
        if (pending.length() > 0) parts.add(activity.getString(
                pending.has("conflict") ? R.string.book_conflict_pending : R.string.book_sync_pending));
        return String.join(" · ", parts);
    }

    private static List<String> tags(JSONObject value) {
        List<String> tags = new ArrayList<>();
        JSONArray list = value.optJSONArray("tags");
        if (list != null) for (int i = 0; i < list.length(); i++) tags.add(list.optString(i));
        return tags;
    }

    private List<JSONObject> groups() {
        List<JSONObject> groups = new ArrayList<>();
        entries().keys().forEachRemaining(key -> {
            JSONObject entry = object(entries(), key);
            if (key.startsWith("group:") && !entry.optBoolean("deleted")) groups.add(entry);
        });
        groups.sort((a, b) -> object(a, "value").optString("name").compareToIgnoreCase(object(b, "value").optString("name")));
        return groups;
    }

    public void openDevice(MobileUi ui, JSONObject device, Runnable wake) {
        if (active && available()) editor(ui, "personal", device.optString("uuid"), device.optString("name"));
    }

    public void openGroups(MobileUi ui, JSONArray live) {
        List<String> labels = new ArrayList<>();
        List<Runnable> actions = new ArrayList<>();
        labels.add(activity.getString(R.string.book_new_group));
        actions.add(() -> editor(ui, "group", UUID.randomUUID().toString(), activity.getString(R.string.book_new_group)));
        LinkedHashSet<String> refs = new LinkedHashSet<>();
        entries().keys().forEachRemaining(refs::add);
        object(view, "drafts").keys().forEachRemaining(refs::add);
        if (live != null) for (int i = 0; i < live.length(); i++) {
            JSONObject device = live.optJSONObject(i);
            if (device == null) continue;
            refs.remove("personal:" + device.optString("uuid"));
        }
        for (String ref : refs) {
            String[] pair = ref.split(":", 2);
            if (pair.length != 2) continue;
            String kind = pair[0], id = pair[1];
            if (entry(kind, id).optBoolean("deleted") && draft(kind, id).length() == 0) continue;
            String label = "group".equals(kind) ? value(kind, id).optString("name") : value(kind, id).optString("alias");
            String title = label.isEmpty() ? id : label;
            String detail = details(kind, id);
            String heading = "group".equals(kind) ? title : activity.getString(R.string.book_outside_directory, title);
            labels.add(detail.isEmpty() ? heading : heading + " · " + detail);
            actions.add(() -> editor(ui, kind, id, title));
        }
        String token = token();
        ui.alert().setTitle(R.string.devices_groups).setItems(labels.toArray(new String[0]),
                (dialog, which) -> { if (active && token.equals(token())) actions.get(which).run(); })
                .setNegativeButton(R.string.acct_close, null).show();
    }

    private void editor(MobileUi ui, String kind, String id, String title) {
        if (editing) return;
        String token = token();
        JSONObject ref = data("kind", kind, "id", id);
        JSONObject pending = draft(kind, id);
        if (pending.length() > 0) {
            JSONObject conflict = object(pending, "conflict");
            var dialog = ui.alert().setTitle(title).setNegativeButton(R.string.acct_close, null);
            if (conflict.length() > 0) {
                JSONObject write = object(pending, "write");
                dialog.setItems(new String[]{activity.getString(R.string.book_keep_server),
                        activity.getString(R.string.book_overwrite_server), activity.getString(R.string.book_merge_edits)},
                        (d, which) -> edit(token, ref, conflict, null, new String[]{"discard", "overwrite", "merge"}[which]));
                dialog.setTitle(activity.getString(R.string.book_conflict_details, title, summary(conflict), summary(write)));
            } else {
                dialog.setMessage(R.string.book_draft_pending).setNeutralButton(R.string.book_discard_draft,
                        (d, w) -> edit(token, ref, new JSONObject(), null, "discard"));
            }
            dialog.show();
            return;
        }
        JSONObject base = entry(kind, id);
        JSONObject value = value(kind, id);
        boolean group = kind.equals("group");
        LinearLayout form = ui.vertical();
        form.setPadding(ui.dp(22), ui.dp(8), ui.dp(22), ui.dp(8));
        EditText name = ui.input(activity.getString(group ? R.string.book_group_name : R.string.book_device_alias),
                value.optString(group ? "name" : "alias"), InputType.TYPE_CLASS_TEXT);
        form.addView(name);
        EditText tags = ui.input(activity.getString(R.string.book_tags), String.join("\n", tags(value)),
                InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_MULTI_LINE);
        CheckBox pin = ui.checkbox(R.string.book_pin, value.optBoolean("pinned"));
        String[] chosenGroup = {value.optString("groupID")};
        if (!group) {
            var choose = ui.button(activity.getString(R.string.book_group_value,
                    value("group", chosenGroup[0]).optString("name", activity.getString(R.string.book_ungrouped))), false);
            choose.setOnClickListener(v -> {
                List<JSONObject> groups = groups();
                List<String> names = new ArrayList<>();
                names.add(activity.getString(R.string.book_ungrouped));
                groups.forEach(item -> names.add(object(item, "value").optString("name")));
                ui.alert().setTitle(R.string.book_group).setItems(names.toArray(new String[0]), (d, which) -> {
                    chosenGroup[0] = which == 0 ? "" : object(groups.get(which - 1), "ref").optString("id");
                    choose.setText(activity.getString(R.string.book_group_value, names.get(which)));
                }).show();
            });
            var chooseLayout = new LinearLayout.LayoutParams(-1, -2);
            var tagsLayout = new LinearLayout.LayoutParams(-1, -2);
            chooseLayout.topMargin = tagsLayout.topMargin = ui.dp(8);
            form.addView(choose, chooseLayout);
            form.addView(tags, tagsLayout);
            form.addView(pin);
        }
        var dialog = ui.alert().setTitle(title).setView(form).setNegativeButton(R.string.cancel, null)
                .setPositiveButton(R.string.hub_save, (d, w) -> {
                    String text = name.getText().toString().trim();
                    if (group) edit(token, ref, base, data("name", text), "");
                    else {
                        JSONArray list = new JSONArray();
                        for (String tag : tags.getText().toString().split("\n")) if (!tag.trim().isEmpty()) list.put(tag.trim());
                        edit(token, ref, base, data("alias", text, "groupID", chosenGroup[0], "tags", list, "pinned", pin.isChecked()), "");
                    }
                });
        if (base.optLong("version") > 0 && !base.optBoolean("deleted")) {
            dialog.setNeutralButton(group ? R.string.book_delete_group : R.string.book_clear_profile,
                    (d, w) -> edit(token, ref, base, null, ""));
        }
        dialog.show();
    }

    private String summary(JSONObject entry) {
        if (entry.optBoolean("delete") || entry.optBoolean("deleted")) return activity.getString(R.string.book_deleted);
        JSONObject value = object(entry, "value");
        if (value.length() == 0) return activity.getString(R.string.book_empty);
        return String.join(" · ",
                value.optString("name", value.optString("alias", activity.getString(R.string.book_default_name))),
                String.join(activity.getString(R.string.book_tag_separator), tags(value)),
                value.optString("groupID").isEmpty() ? activity.getString(R.string.book_ungrouped) : value.optString("groupID"),
                activity.getString(value.optBoolean("pinned") ? R.string.book_pinned : R.string.book_unpinned));
    }

    private void edit(String token, JSONObject ref, JSONObject base, JSONObject value, String resolution) {
        if (!active || editing || !token.equals(token())) return;
        JSONObject params = data("epoch", epoch, "token", token, "ref", ref, "baseVersion", base.optLong("version"),
                "base", base.optJSONObject("value"), "value", value, "resolve", resolution);
        editing = true;
        int requested = generation;
        account.call("directory.book.edit", params, (result, error) -> {
            if (!active || requested != generation) return;
            editing = false;
            if (result != null) view = result;
            issue = error;
            changed.run();
            if (online) {
                main.removeCallbacks(pull);
                main.post(pull);
            }
        });
    }
}
