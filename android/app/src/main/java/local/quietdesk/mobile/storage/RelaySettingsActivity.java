package local.quietdesk.mobile.storage;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.Context;
import android.content.Intent;
import android.graphics.Bitmap;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.Gravity;
import android.view.View;
import android.view.WindowManager;
import android.view.inputmethod.InputMethodManager;
import android.widget.Button;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;
import java.util.Locale;
import local.quietdesk.mobile.ActionSheet;
import local.quietdesk.mobile.AppLanguage;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.MobileUi.Icon;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.core.NativeBridge;
import local.quietdesk.mobile.host.HostCaptureService;
import local.quietdesk.mobile.qr.OfflineQr;
import local.quietdesk.mobile.qr.QrScannerActivity;
import local.quietdesk.mobile.storage.RelayNodeStore.RelayNode;
import local.quietdesk.mobile.account.AccountManager;
import org.json.JSONArray;
import org.json.JSONObject;

import static android.view.ViewGroup.LayoutParams.MATCH_PARENT;
import static android.view.ViewGroup.LayoutParams.WRAP_CONTENT;

/** A single navigation level for offline relay review, editing and inspection. */
public final class RelaySettingsActivity extends Activity {
    static final int SCAN = 102;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final Runnable conceal = this::hideCode;
    private final HostCaptureService.SnapshotListener sharing = state -> {
        if (HostCaptureService.isSharingActive()) runOnUiThread(this::hideCode);
    };
    private AlertDialog codeWindow;
    private ScrollView scroll;
    private LinearLayout body;
    private TextView heading;
    private RelayForm editor;
    private long revision;
    private java.util.List<String> accountRows = java.util.List.of();
    private final AccountManager.Listener accountListener = (state, error) -> {
        java.util.List<String> next = new java.util.ArrayList<>();
        for (var entry : RelayNodeStore.accountNodes(state)) {
            var node = entry.node;
            next.add(node.accountRelayID + "|" + node.endpoint + "|" + node.name + "|" + node.fingerprint);
        }
        if (!next.equals(accountRows) && editor == null) home();
        accountRows = next;
    };
    MobileUi ui;
    RelayNodeStore store;

    @Override protected void attachBaseContext(Context base) { super.attachBaseContext(AppLanguage.wrap(base)); }

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        ui = new MobileUi(this);
        store = new DeviceRecordStore(this).relays;
        LinearLayout screen = ui.vertical();
        screen.setBackgroundColor(ui.page);
        ui.applySystemInsets(screen, ui.page, ui.page);
        LinearLayout bar = ui.horizontal();
        var back = ui.iconButton(Icon.BACK, getString(R.string.relay_back));
        back.setOnClickListener(v -> onBackPressed());
        bar.addView(back, new LinearLayout.LayoutParams(ui.dp(54), ui.dp(54)));
        heading = ui.text("", 22, ui.text, true);
        heading.setAccessibilityHeading(true);
        bar.addView(heading, new LinearLayout.LayoutParams(0, WRAP_CONTENT, 1f));
        screen.addView(bar);
        scroll = new ScrollView(this);
        body = ui.vertical();
        body.setPadding(ui.dp(18), 0, ui.dp(18), ui.dp(24));
        scroll.addView(body, new ScrollView.LayoutParams(getResources().getConfiguration().screenWidthDp > 640 ?
                ui.dp(640) : MATCH_PARENT, WRAP_CONTENT, Gravity.CENTER_HORIZONTAL));
        screen.addView(scroll, new LinearLayout.LayoutParams(MATCH_PARENT, 0, 1f));
        setContentView(screen);
        home();
    }

    @Override protected void onStart() {
        super.onStart();
        HostCaptureService.addListener(sharing);
        AccountManager.get(this).addListener(accountListener);
    }

    @Override protected void onStop() {
        HostCaptureService.removeListener(sharing);
        AccountManager.get(this).removeListener(accountListener);
        super.onStop();
    }

    @Override protected void onPause() {
        hideCode();
        super.onPause();
    }

    @Override protected void onDestroy() {
        ++revision;
        if (editor != null) editor.close();
        super.onDestroy();
    }

    @Override public void onBackPressed() {
        if (editor == null) { super.onBackPressed(); return; }
        if (!editor.changed()) { home(); return; }
        ui.alert().setTitle(R.string.relay_unsaved).setNegativeButton(android.R.string.cancel, null)
                .setPositiveButton(R.string.relay_discard, (d, w) -> home()).show();
    }

    private void reset(int title) {
        ++revision;
        if (editor != null) editor.close();
        editor = null;
        InputMethodManager keyboard = getSystemService(InputMethodManager.class);
        if (keyboard != null) keyboard.hideSoftInputFromWindow(scroll.getWindowToken(), 0);
        body.removeAllViews();
        heading.setText(title);
        scroll.scrollTo(0, 0);
    }

    void home() {
        reset(R.string.profile_advanced);
        hint(body, R.string.relay_info);
        action(body, R.string.relay_add, true, () -> edit(null, null));
        Button scan = action(body, R.string.relay_scan, false, () -> startActivityForResult(
                new Intent(this, QrScannerActivity.class).putExtra(QrScannerActivity.EXTRA_RELAY_ONLY, true), SCAN));
        scan.setCompoundDrawablesRelativeWithIntrinsicBounds(ui.icon(Icon.SCAN, 20, ui.brand), null, null, null);
        var nodes = store.list();
        for (boolean synced : new boolean[]{false, true}) {
            boolean first = true;
            for (RelayNode node : nodes) {
                if (node.accountRelayID.isEmpty() == synced) continue;
                if (first) {
                    add(body, ui.text(getString(synced ? R.string.relay_account : R.string.relay_local), 18, ui.text, true), 22);
                    if (synced) hint(body, R.string.relay_account_hint);
                    first = false;
                }
                node(node, synced);
            }
            if (!synced && first) hint(body, R.string.relay_empty);
        }
    }

    private void node(RelayNode node, boolean synced) {
        LinearLayout box = card();
        String title = node.name.isEmpty() ? node.endpoint : node.name;
        LinearLayout row = ui.horizontal();
        row.addView(ui.text(title, 17, ui.text, true), new LinearLayout.LayoutParams(0, WRAP_CONTENT, 1));
        if (!synced) {
            var more = ui.iconButton(Icon.MORE, getString(R.string.profile_more) + " · " + title);
            more.setOnClickListener(v -> {
                ActionSheet menu = new ActionSheet(this, title, node.endpoint);
                menu.item(Icon.EDIT, getString(R.string.relay_edit), true, () -> edit(node, null));
                menu.item(Icon.SCAN, getString(R.string.relay_qr), true, () -> confirmExport(node));
                menu.item(Icon.TRASH, getString(R.string.relay_remove), true, true, () -> remove(node, title));
                menu.show();
            });
            row.addView(more, new LinearLayout.LayoutParams(ui.dp(48), ui.dp(48)));
        }
        box.addView(row);
        if (!node.name.isEmpty()) add(box, ui.text(node.endpoint, 14, ui.muted, false), 4);
        if (node.fingerprint.isEmpty()) hint(box, R.string.relay_system);
        else add(box, ui.text(getString(R.string.relay_pin) + "\n" + node.fingerprint, 12, ui.muted, false), 5);
        if (!synced) {
            action(box, node.enabled ? R.string.relay_disable : R.string.relay_enable, false, () -> {
                if (!store.setEnabled(node, !node.enabled)) message(R.string.relay_storage_error);
                home();
            });
        }
        TextView status = ui.text("", 14, ui.muted, false);
        status.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        status.setVisibility(View.GONE);
        add(box, status, 8);
        Button inspect = ui.button(getString(R.string.relay_test), false);
        inspect.setEnabled(node.enabled);
        inspect.setOnClickListener(v -> inspect(node, status, inspect));
        add(box, inspect, 10);
    }

    private void remove(RelayNode node, String title) {
        ui.alert().setTitle(R.string.relay_remove).setMessage(getString(R.string.relay_confirm_remove, title))
                .setNegativeButton(android.R.string.cancel, null).setPositiveButton(R.string.acct_remove, (d, w) -> {
                    if (store.find(node.endpoint) != node) message(R.string.relay_replaced);
                    else if (!store.remove(node.endpoint)) message(R.string.relay_storage_error);
                    home();
                }).show();
    }

    private void edit(RelayNode existing, RelayCode incoming) {
        if (existing != null && (store.find(existing.endpoint) != existing || !existing.accountRelayID.isEmpty())) {
            message(R.string.relay_replaced); home(); return;
        }
        reset(incoming != null ? R.string.relay_review : existing == null ? R.string.relay_add : R.string.relay_edit);
        editor = new RelayForm(this, existing, incoming);
    }

    @Override protected void onActivityResult(int request, int result, Intent response) {
        super.onActivityResult(request, result, response);
        if (request != SCAN) return;
        if (result == QrScannerActivity.RESULT_MANUAL_ENTRY) { edit(null, null); return; }
        if (result != RESULT_OK || response == null) return;
        RelayCode code = RelayCode.parse(response.getStringExtra(QrScannerActivity.EXTRA_RELAY));
        response.removeExtra(QrScannerActivity.EXTRA_RELAY);
        if (code == null) { message(R.string.relay_bad_code); return; }
        RelayNode existing = store.find(code.endpoint);
        edit(existing, code);
    }

    private void inspect(RelayNode node, TextView status, Button inspect) {
        long current = revision;
        inspect.setEnabled(false);
        status.setVisibility(View.VISIBLE);
        status.setText(R.string.relay_testing);
        status.setTextColor(ui.muted);
        new Thread(() -> {
            try {
                var result = store.resolve(node.endpoint, node.accountRelayID);
                if (result == null || result.node == null || !result.node.accountRelayID.equals(node.accountRelayID) ||
                        !node.fingerprint.equals(result.node.fingerprint) ||
                        (node.accountRelayID.isEmpty() && result.node != node)) throw new IllegalArgumentException();
                JSONObject query = new JSONObject().put("endpoint", node.endpoint).put("accessKey", result.accessKey);
                if (!node.pinnedCertBase64.isEmpty()) query.put("pinnedCert", node.pinnedCertBase64);
                if (!node.fingerprint.isEmpty()) query.put("certSHA256", node.fingerprint);
                JSONObject response = new JSONObject(NativeBridge.relayInspectNode(query.toString()));
                if (!response.optBoolean("ok")) throw new IllegalStateException();
                String report = getString(R.string.relay_online);
                if (!response.isNull("latencyMs")) report += " · " + getString(R.string.relay_rtt) + " "
                        + String.format(Locale.ROOT, "%.1f ms", response.getDouble("latencyMs"));
                if (!response.isNull("serverVersion")) report += "\n" + getString(R.string.relay_version) + " " + response.optString("serverVersion");
                JSONArray caps = response.optJSONArray("capabilities");
                if (caps != null && caps.length() > 0) report += "\n" + getString(R.string.relay_capabilities) + " " +
                        caps.join(" · ").replace("\"", "");
                String description = report;
                runOnUiThread(() -> finishCheck(current, status, inspect, description, ui.success));
            } catch (Exception failure) {
                runOnUiThread(() -> finishCheck(current, status, inspect, getString(R.string.relay_test_failed), ui.danger));
            }
        }, "quietdesk-relay-inspect").start();
    }

    private void finishCheck(long current, TextView status, Button inspect, String message, int color) {
        if (current != revision || isFinishing() || isDestroyed()) return;
        inspect.setEnabled(true);
        status.setTextColor(color);
        status.setText(message);
    }

    private void confirmExport(RelayNode node) {
        if (HostCaptureService.isSharingActive()) { message(R.string.relay_wait_share); return; }
        ui.alert().setTitle(R.string.relay_qr).setMessage(R.string.relay_sensitive)
                .setNegativeButton(android.R.string.cancel, null)
                .setPositiveButton(R.string.relay_reveal, (d, which) -> reveal(node)).show();
    }

    private void reveal(RelayNode node) {
        if (!node.accountRelayID.isEmpty() || node != store.find(node.endpoint)) { message(R.string.relay_replaced); return; }
        if (HostCaptureService.isSharingActive()) { message(R.string.relay_wait_share); return; }
        String payload = RelayCode.encode(node, store.loadAccessKey(node.endpoint));
        Bitmap code = OfflineQr.render(payload, ui.dp(320));
        if (code == null) { message(R.string.relay_qr_unavailable); return; }
        ImageView image = new ImageView(this);
        image.setImageBitmap(code);
        image.setContentDescription(getString(R.string.relay_qr));
        image.setAdjustViewBounds(true);
        AlertDialog dialog = ui.alert().setTitle(R.string.relay_qr).setView(image)
                .setPositiveButton(R.string.relay_close, null).create();
        if (dialog.getWindow() != null) dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        dialog.setOnDismissListener(closed -> {
            image.setImageDrawable(null);
            if (codeWindow == dialog) { codeWindow = null; main.removeCallbacks(conceal); }
        });
        codeWindow = dialog;
        dialog.show();
        main.postDelayed(conceal, 60000);
    }

    private void hideCode() {
        if (codeWindow != null) codeWindow.dismiss();
        main.removeCallbacks(conceal);
        codeWindow = null;
    }

    void message(int id) { Toast.makeText(this, id, Toast.LENGTH_LONG).show(); }

    LinearLayout card() {
        LinearLayout box = ui.vertical();
        box.setPadding(ui.dp(15), ui.dp(15), ui.dp(15), ui.dp(15));
        box.setBackground(ui.background(ui.surface, 16, ui.line));
        add(body, box, 12);
        return box;
    }

    void add(LinearLayout parent, View item, int gap) {
        var layout = new LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT);
        layout.topMargin = ui.dp(gap);
        parent.addView(item, layout);
    }

    void hint(LinearLayout parent, int message) {
        add(parent, ui.text(getString(message), 14, ui.muted, false), 9);
    }

    Button action(LinearLayout parent, int label, boolean primary, Runnable task) {
        var button = ui.button(getString(label), primary);
        button.setOnClickListener(v -> task.run());
        add(parent, button, 10);
        return button;
    }
}
