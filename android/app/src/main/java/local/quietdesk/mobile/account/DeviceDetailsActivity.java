package local.quietdesk.mobile.account;

import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.graphics.Color;
import android.graphics.drawable.GradientDrawable;
import android.os.Bundle;
import android.view.Gravity;
import android.view.View;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;
import java.util.Locale;
import local.quietdesk.mobile.AppLanguage;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.MobileUi.Icon;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.files.AccountFilesActivity;
import local.quietdesk.mobile.session.SessionActivity;
import org.json.JSONObject;

/** Keeps the native activity back stack intact while a desktop or file session is open. */
public final class DeviceDetailsActivity extends Activity {
    private MobileUi ui;
    private LinearLayout content;
    private TextView heading;
    private DeviceRoute route;
    private String savedRecord;
    private DeviceDirectory directory;
    private boolean resumed;
    private final AccountManager.Listener updates = (state, error) -> {
        directory.reconcile(state);
        render();
    };

    public static void open(Activity activity, DeviceRoute route, String record) {
        Intent intent = route.put(new Intent(activity, DeviceDetailsActivity.class));
        intent.putExtra(SessionActivity.EXTRA_RECORD_ID, record);
        activity.startActivity(intent);
        activity.overridePendingTransition(R.anim.qd_route_in, R.anim.qd_route_hold);
    }

    @Override protected void attachBaseContext(Context base) {
        super.attachBaseContext(AppLanguage.wrap(base));
    }

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        ui = new MobileUi(this);
        route = DeviceRoute.read(getIntent());
        savedRecord = getIntent().getStringExtra(SessionActivity.EXTRA_RECORD_ID);
        directory = new DeviceDirectory(this, this::render);
        LinearLayout root = ui.vertical();
        root.setBackgroundColor(ui.page);
        LinearLayout header = ui.horizontal();
        View back = ui.iconButton(Icon.BACK, getString(R.string.acct_back));
        back.setOnClickListener(v -> finish());
        header.addView(back, new LinearLayout.LayoutParams(ui.dp(52), ui.dp(52)));
        heading = ui.text("", 20, ui.text, true);
        heading.setAccessibilityHeading(true);
        heading.setMaxLines(2);
        heading.setEllipsize(android.text.TextUtils.TruncateAt.END);
        header.addView(heading, new LinearLayout.LayoutParams(0, -2, 1));
        root.addView(header);
        ScrollView scroll = new ScrollView(this);
        content = ui.vertical();
        int side = Math.max(ui.dp(16), (getResources().getDisplayMetrics().widthPixels - ui.dp(610)) / 2);
        content.setPadding(side, ui.dp(10), side, ui.dp(24));
        scroll.addView(content);
        root.addView(scroll, new LinearLayout.LayoutParams(-1, 0, 1));
        setContentView(root);
        ui.applySystemInsets(root, ui.page, ui.page);
    }

    @Override protected void onStart() {
        super.onStart();
        AccountManager.get(this).addListener(updates);
    }

    @Override protected void onResume() {
        super.onResume();
        resumed = true;
        render();
    }

    @Override protected void onPause() {
        resumed = false;
        super.onPause();
    }

    @Override protected void onStop() {
        AccountManager.get(this).removeListener(updates);
        directory.stop();
        super.onStop();
    }

    private JSONObject current() {
        return route.resolve(AccountManager.get(this).state());
    }

    private String name(JSONObject peer) {
        return directory.title(route.uuid(), peer.optString("name"));
    }

    private void render() {
        if (isFinishing() || !resumed) return;
        JSONObject peer = current();
        content.removeAllViews();
        heading.setText(peer == null ? getString(R.string.device_details) : name(peer));
        if (peer == null) {
            content.addView(ui.text(getString(R.string.acct_directory_changed), 15, ui.muted, false));
            return;
        }
        boolean available = DeviceRoute.available(peer);
        boolean online = peer.optBoolean("online");
        String status = AccountActivity.deviceStatus(peer);
        status = online ? getString(R.string.acct_status_online, status) : "○ " + status;
        content.addView(ui.text(status, 15, online ? ui.success : ui.muted, true));
        String connectTitle = getString(R.string.device_connect);
        Button desktop = ui.button(available ? connectTitle + "  ›" : AccountActivity.deviceStatus(peer), true);
        desktop.setTextSize(18);
        desktop.setCompoundDrawablesWithIntrinsicBounds(null, ui.icon(Icon.MONITOR, 62, Color.WHITE), null, null);
        desktop.setCompoundDrawablePadding(ui.dp(14));
        GradientDrawable cover = new GradientDrawable(GradientDrawable.Orientation.TL_BR,
                new int[] {0xFF358DB8, MobileUi.BLUE, 0xFF172956});
        cover.setCornerRadius(ui.dp(18));
        desktop.setBackground(new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x55FFFFFF), cover, null));
        desktop.setMinimumHeight(ui.dp(192));
        desktop.setEnabled(available);
        desktop.setAlpha(available ? 1 : .66f);
        desktop.setOnClickListener(v -> startDesktop(false));
        add(desktop);
        LinearLayout tools = getResources().getConfiguration().fontScale > 1.3f ? ui.vertical() : ui.horizontal();
        tools.setBackground(ui.background(ui.surface, 16, ui.line));
        tool(tools, getString(R.string.device_files), Icon.FILES, available, this::openFiles);
        tool(tools, getString(R.string.device_view), Icon.EYE, available, () -> startDesktop(true));
        if (platform(peer).equals("macOS")) {
            tool(tools, getString(R.string.device_apps), Icon.APPS, available, () -> {
                JSONObject live = current();
                if (DeviceRoute.available(live)) SessionActivity.launchDevice(this, route, name(live), savedRecord, false, true);
                else unavailable();
            });
        }
        add(tools);
        LinearLayout facts = ui.vertical();
        facts.setBackground(ui.background(ui.surface, 16, ui.line));
        facts.setPadding(ui.dp(16), ui.dp(10), ui.dp(16), ui.dp(10));
        fact(facts, getString(R.string.devices_by_id), AccountActivity.formatDeviceId(route.nid()));
        fact(facts, getString(R.string.acct_device_platform), platform(peer));
        fact(facts, getString(R.string.acct_device_model), peer.optString("model"));
        fact(facts, getString(R.string.relay_version), peer.optString("appVersion"));
        fact(facts, getString(R.string.acct_address_book), directory.details("personal", route.uuid()));
        add(facts);
        if (directory.available()) action(getString(R.string.device_profile), true, () -> {
            JSONObject live = current();
            if (live != null) directory.openDevice(ui, live, null);
        });
    }

    public static String platform(JSONObject peer) {
        return switch (peer.optString("platform").toLowerCase(Locale.ROOT)) {
            case "macos", "darwin" -> "macOS";
            case "windows" -> "Windows";
            case "android" -> "Android";
            case "ios" -> "iOS";
            default -> peer.optString("platform");
        };
    }

    private void startDesktop(boolean viewOnly) {
        JSONObject peer = current();
        if (!DeviceRoute.available(peer)) { unavailable(); return; }
        SessionActivity.launchDevice(this, route, name(peer), savedRecord, viewOnly, false);
    }

    private void openFiles() {
        JSONObject peer = current();
        if (!DeviceRoute.available(peer)) { unavailable(); return; }
        AccountFilesActivity.open(this, route, name(peer));
    }

    private void unavailable() {
        Toast.makeText(this, getString(R.string.acct_device_refresh), Toast.LENGTH_SHORT).show();
        render();
    }

    private void add(View view) {
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(-1, -2);
        params.topMargin = ui.dp(14);
        content.addView(view, params);
    }

    private void fact(LinearLayout parent, String label, String value) {
        if (value.isEmpty()) return;
        LinearLayout row = ui.horizontal();
        row.setPadding(0, ui.dp(6), 0, ui.dp(6));
        row.addView(ui.text(label, 14, ui.muted, false));
        TextView detail = ui.text(value, 14, ui.text, true);
        detail.setGravity(Gravity.END);
        detail.setPadding(ui.dp(12), 0, 0, 0);
        row.addView(detail, new LinearLayout.LayoutParams(0, -2, 1));
        parent.addView(row);
    }

    private void action(String label, boolean enabled, Runnable click) {
        Button button = ui.button(label, false);
        button.setEnabled(enabled);
        button.setAlpha(enabled ? 1 : .5f);
        button.setOnClickListener(v -> click.run());
        add(button);
    }

    private void tool(LinearLayout row, String label, Icon icon, boolean enabled, Runnable click) {
        Button button = ui.button(label, false);
        button.setBackground(ui.ripple(Color.TRANSPARENT, 14, Color.TRANSPARENT));
        button.setCompoundDrawablesWithIntrinsicBounds(null, ui.icon(icon, 22, ui.brand), null, null);
        button.setCompoundDrawablePadding(ui.dp(7));
        button.setMinimumHeight(ui.dp(78));
        button.setEnabled(enabled);
        button.setAlpha(enabled ? 1 : .5f);
        button.setOnClickListener(v -> click.run());
        row.addView(button, row.getOrientation() == LinearLayout.VERTICAL ? new LinearLayout.LayoutParams(-1, -2)
                : new LinearLayout.LayoutParams(0, -2, 1));
    }
}
