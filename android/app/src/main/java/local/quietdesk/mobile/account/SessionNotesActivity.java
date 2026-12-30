package local.quietdesk.mobile.account;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.Context;
import android.os.Bundle;
import android.text.InputType;
import android.view.View;
import android.view.WindowManager;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import java.nio.charset.StandardCharsets;
import java.text.DateFormat;
import java.util.Date;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.AppLanguage;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.host.HostCaptureService;
import org.json.JSONArray;
import org.json.JSONObject;

public final class SessionNotesActivity extends Activity {
    private record Draft(String session, String body) {}

    private MobileUi ui;
    private AccountManager account;
    private SessionNotesScope scope;
    private LinearLayout rows;
    private Button refresh;
    private TextView status;
    private JSONArray notes;
    private JSONObject opened;
    private Draft retry;
    private AlertDialog dialog;
    private String message = "";
    private boolean expired;
    private boolean active;
    private boolean busy;
    private int visibleGeneration;
    private final AccountManager.Listener listener = this::updateAccount;
    private final Runnable refreshNotes = this::poll;

    @Override protected void attachBaseContext(Context base) {
        super.attachBaseContext(AppLanguage.wrap(base));
    }

    @Override protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        account = AccountManager.get(this);
        scope = SessionNotesScope.from(account.state());
        ui = new MobileUi(this);
        LinearLayout root = ui.vertical();
        root.setBackgroundColor(ui.page);
        root.setPadding(ui.dp(16), ui.dp(8), ui.dp(16), ui.dp(12));
        ui.applySystemInsets(root, ui.page, ui.page);
        LinearLayout header = ui.horizontal();
        TextView title = ui.text(getString(R.string.profile_notes), 20, ui.text, true);
        title.setAccessibilityHeading(true);
        header.addView(title, new LinearLayout.LayoutParams(0, -2, 1));
        button(header, getString(R.string.acct_back), false, this::finish);
        root.addView(header);
        refresh = button(root, getString(R.string.notes_refresh), false, this::reload);
        status = ui.text("", 14, ui.text, false);
        status.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        root.addView(status);
        ScrollView scroll = new ScrollView(this);
        rows = ui.vertical();
        scroll.addView(rows);
        root.addView(scroll, new LinearLayout.LayoutParams(-1, 0, 1));
        setContentView(root);
    }

    @Override protected void onResume() {
        super.onResume();
        account.addListener(listener);
    }

    @Override protected void onPause() {
        account.removeListener(listener);
        clearVisible();
        render();
        super.onPause();
    }

    private boolean current(JSONObject state) {
        return scope != null && scope.equals(SessionNotesScope.from(state));
    }

    private void updateAccount(JSONObject state, String failure) {
        boolean sameLogin = current(state);
        boolean online = sameLogin && AccountActivity.object(state, "server").optBoolean("reachable") && failure.isEmpty();
        if (!sameLogin) retry = null;
        if (online == active) {
            if (!online) render();
            return;
        }
        if (online) {
            active = true;
            reload();
        } else {
            clearVisible();
            render();
        }
    }

    private void clearVisible() {
        active = false;
        visibleGeneration++;
        busy = false;
        notes = null;
        opened = null;
        expired = false;
        message = "";
        rows.removeCallbacks(refreshNotes);
        if (dialog != null) dialog.dismiss();
    }

    private void reload() {
        if (!canAct() || dialog != null) return;
        perform("list", null, null);
    }

    private void poll() {
        if (dialog == null) perform("list", null, null, true);
    }

    private boolean canAct() {
        return active && !busy && scope.online(account.state());
    }

    private void perform(String action, String session, String body) {
        perform(action, session, body, false);
    }

    private void perform(String action, String session, String body, boolean quiet) {
        if (!canAct()) return;
        busy = true;
        rows.removeCallbacks(refreshNotes);
        int generation = visibleGeneration;
        if (!quiet) render();
        scope.call(account, action, session, body, (reply, error) -> {
            if (error.isEmpty() && "cancel".equals(action)) {
                HostCaptureService.recordNoteDecision(scope, session, HostCaptureService.SessionNoteDecision.REVOKED);
            }
            if (generation != visibleGeneration || !active || !scope.online(account.state())) return;
            busy = false;
            boolean changed = !message.equals(error);
            message = error;
            if (error.isEmpty()) {
                switch (action) {
                    case "list" -> changed |= replaceList(reply.optJSONArray("notes"));
                    case "open" -> {
                        JSONArray result = reply.optJSONArray("notes");
                        opened = result == null ? null : result.optJSONObject(0);
                        if (!sameSession(opened, session) || !"incoming".equals(opened.optString("direction"))
                                || !"delivered".equals(opened.optString("state"))) {
                            opened = null;
                            message = getString(R.string.notes_read_failed);
                        }
                    }
                    default -> {
                        if (retry != null && retry.session().equals(session)) retry = null;
                        if (sameSession(opened, session)) opened = null;
                        reload();
                        return;
                    }
                }
            } else if ("list".equals(action)) {
                changed |= notes != null;
                notes = null;
                opened = null;
            }
            if (!quiet || changed) render();
            rows.postDelayed(refreshNotes, 10000);
        });
    }

    private boolean replaceList(JSONArray next) {
        String previous = notes == null ? "" : notes.toString();
        boolean expiredBefore = expired;
        for (int i = 0; notes != null && i < notes.length(); i++) {
            JSONObject note = notes.optJSONObject(i);
            if (note != null && hasExpired(note)) expired = true;
        }
        notes = next == null ? new JSONArray() : next;
        for (int i = 0; i < notes.length(); i++) {
            JSONObject note = notes.optJSONObject(i);
            if (note != null && "incoming".equals(note.optString("direction"))) note.remove("body");
        }
        if (opened != null && !listed(opened.optString("session"), "delivered")) opened = null;
        if (retry != null && !listed(retry.session(), "allowed")) retry = null;
        return expired != expiredBefore || !previous.equals(notes.toString());
    }

    private boolean listed(String session, String state) {
        for (int i = 0; i < notes.length(); i++) {
            JSONObject row = notes.optJSONObject(i);
            if (sameSession(row, session) && state.equals(row.optString("state"))) return true;
        }
        return false;
    }

    private static boolean sameSession(JSONObject item, String session) {
        return item != null && item.optString("session").equals(session);
    }

    private static boolean hasExpired(JSONObject note) {
        long expiry = note.optLong("expiresAt");
        return expiry > 0 && expiry <= System.currentTimeMillis() / 1000;
    }

    private void render() {
        rows.removeAllViews();
        refresh.setEnabled(canAct());
        if (!active) {
            status.setText(current(account.state()) ? getString(R.string.notes_unavailable) : getString(R.string.notes_login_changed));
            return;
        }
        status.setText(busy ? getString(R.string.notes_processing) : !message.isEmpty() ? message :
                expired ? getString(R.string.notes_some_expired) : notes != null && notes.length() == 0 ? getString(R.string.notes_none) : "");
        rows.addView(ui.text(getString(R.string.notes_policy), 14, ui.muted, false));
        for (int i = 0; notes != null && i < notes.length(); i++) {
            JSONObject note = notes.optJSONObject(i);
            if (note != null) row(note);
        }
    }

    private void row(JSONObject note) {
        String id = note.optString("session");
        if (id.isEmpty()) return;
        boolean incoming = "incoming".equals(note.optString("direction"));
        boolean expired = hasExpired(note);
        JSONObject displayed = sameSession(opened, id) ? opened : note;
        String state = displayed.optString("state");
        TextView heading = ui.text(getString(incoming ? R.string.notes_from : R.string.notes_to,
                note.optString("deviceName"), note.optInt("deviceNid")), 16, ui.text, true);
        heading.setPadding(0, ui.dp(16), 0, 0);
        heading.setAccessibilityHeading(true);
        rows.addView(heading);
        if (expired) {
            rows.addView(ui.text(getString(R.string.roster_expired), 14, ui.muted, false));
            return;
        }
        long expiry = note.optLong("expiresAt");
        if (expiry > 0) rows.addView(ui.text(getString(R.string.notes_expires,
                DateFormat.getDateTimeInstance().format(new Date(expiry * 1000))), 14, ui.muted, false));
        if (!incoming || displayed == opened) {
            String body = displayed.optString("body");
            if (!body.isEmpty()) rows.addView(ui.text(body, 16, ui.text, false));
        }
        switch (state) {
            case "allowed" -> {
                if (!incoming) {
                    if (retry != null && retry.session().equals(id)) {
                        rows.addView(ui.text(getString(R.string.notes_unconfirmed), 14, ui.muted, false));
                        action(getString(R.string.notes_retry), true, () -> perform("send", id, retry.body()));
                        action(getString(R.string.notes_stop_retry), false, () -> { retry = null; render(); });
                    } else {
                        action(getString(R.string.notes_write), true, () -> compose(id));
                    }
                }
                action(getString(R.string.notes_revoke), false, () -> perform("cancel", id, null));
            }
            case "pending" -> {
                if (incoming) action(getString(R.string.notes_open), true, () -> perform("open", id, null));
                else rows.addView(ui.text(getString(R.string.notes_pending), 14, ui.muted, false));
                action(getString(R.string.notes_retract), false, () -> perform("cancel", id, null));
            }
            case "delivered" -> {
                if (incoming && displayed != opened) action(getString(R.string.notes_view), true, () -> perform("open", id, null));
                else rows.addView(ui.text(getString(R.string.notes_delivered), 14, ui.muted, false));
                action(getString(R.string.notes_delete_both), false, () -> perform("delete", id, null));
            }
        }
    }

    private void compose(String session) {
        if (!canAct()) return;
        EditText field = ui.input(getString(R.string.notes_body), "", InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_MULTI_LINE);
        field.setMinLines(3);
        field.setSaveEnabled(false);
        field.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        AlertDialog compose = ui.alert().setTitle(getString(R.string.notes_compose)).setView(field)
                .setNegativeButton(getString(R.string.cancel), null).setPositiveButton(getString(R.string.notes_send), null).create();
        dialog = compose;
        compose.setOnDismissListener(d -> {
            dialog = null;
            if (canAct()) {
                rows.removeCallbacks(refreshNotes);
                rows.postDelayed(refreshNotes, 10000);
            }
        });
        compose.show();
        compose.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
            if (!canAct()) return;
            String body = field.getText().toString().trim();
            if (body.isEmpty() || body.getBytes(StandardCharsets.UTF_8).length > 2048) {
                field.setError(getString(R.string.notes_length));
                return;
            }
            retry = new Draft(session, body);
            compose.dismiss();
            perform("send", session, body);
        });
    }

    private void action(String label, boolean primary, Runnable run) {
        button(rows, label, primary, run).setEnabled(canAct());
    }

    private Button button(LinearLayout parent, String label, boolean primary, Runnable run) {
        Button button = ui.button(label, primary);
        button.setOnClickListener(v -> run.run());
        parent.addView(button);
        return button;
    }
}
