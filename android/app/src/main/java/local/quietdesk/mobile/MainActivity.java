package local.quietdesk.mobile;

import android.app.Activity;
import android.app.AlertDialog;
import android.app.Dialog;
import android.content.Intent;
import android.content.res.Configuration;
import android.content.res.ColorStateList;
import android.graphics.Color;
import android.os.Bundle;
import android.text.Editable;
import android.text.InputType;
import android.text.TextWatcher;
import android.text.method.PasswordTransformationMethod;
import android.view.Gravity;
import android.view.ViewGroup;
import android.view.Window;
import android.view.WindowManager;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.inputmethod.InputMethodManager;
import android.view.View;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;
import java.util.ArrayList;
import java.util.List;
import java.util.function.Consumer;
import local.quietdesk.mobile.MobileUi.Icon;
import local.quietdesk.mobile.core.NativeBridge;
import local.quietdesk.mobile.host.HostCaptureService;
import local.quietdesk.mobile.host.HostSharingPanel;
import local.quietdesk.mobile.net.LanDiscovery;
import local.quietdesk.mobile.net.WakeOnLan;
import local.quietdesk.mobile.account.AccountActivity;
import local.quietdesk.mobile.account.MutualPage;
import local.quietdesk.mobile.account.ProfileCard;
import local.quietdesk.mobile.account.AccountAddress;
import local.quietdesk.mobile.account.AccountManager;
import local.quietdesk.mobile.account.DeviceDirectory;
import local.quietdesk.mobile.account.DeviceRoute;
import local.quietdesk.mobile.qr.QrScannerActivity;
import local.quietdesk.mobile.session.SessionActivity;
import local.quietdesk.mobile.storage.DeviceRecord;
import local.quietdesk.mobile.storage.DeviceRecordStore;
import local.quietdesk.mobile.storage.RelayNodeStore;
import local.quietdesk.mobile.update.AndroidUpdater;
import org.json.JSONArray;
import org.json.JSONObject;

public final class MainActivity extends Activity {
    public static final String EXTRA_PAGE = "local.quietdesk.mobile.PAGE";
    private final DiagnosticReport.Export diagnosticExport = new DiagnosticReport.Export();
    private static final int REQ_QR_SCAN = 2001;
    private static final String MUTUAL = "mutual";
    private static final String DEVICES = "devices";
    private static final String SHARE = "share";
    private static final String SETTINGS = "settings";
    private static final int MATCH = ViewGroup.LayoutParams.MATCH_PARENT;
    private static final int WRAP = ViewGroup.LayoutParams.WRAP_CONTENT;

    private static final String SHARE_STATE = "sharing_panel";
    private HostSharingPanel sharing;
    private Bundle shareState;
    private boolean personalShare;
    private boolean started, resumed;

    public static Intent shareIntent(android.content.Context context, boolean personal) {
        return new Intent(context, MainActivity.class)
                .addFlags(Intent.FLAG_ACTIVITY_REORDER_TO_FRONT | Intent.FLAG_ACTIVITY_SINGLE_TOP)
                .putExtra(EXTRA_PAGE, SHARE)
                .putExtra(HostSharingPanel.EXTRA_PERSONAL_ASSISTANCE, personal);
    }

    private String destination(Intent intent) {
        return intent.getComponent() != null && intent.getComponent().getClassName().equals("local.quietdesk.mobile.SharingSettings")
                ? SHARE : intent.getStringExtra(EXTRA_PAGE);
    }

    private DeviceRecordStore store;
    private LanDiscovery lanDiscovery;
    private List<LanDiscovery.DiscoveredHost> discoveredHosts = new ArrayList<>();
    private String page = DEVICES;
    private final DevicePage.State deviceState = new DevicePage.State();
    private DevicePage devices;
    private FrameLayout deviceContainer;
    private boolean waitingForLogin;
    private DeviceActions deviceActions;

    private MobileUi ui;
    private ScrollView scroll;
    private FrameLayout navigation;
    private MutualPage mutual;
    private ProfileCard profile;
    private DeviceDirectory directory;
    private final AccountManager.Listener accountListener = (state, error) -> {
        if (mutual != null) mutual.changed(state);
        if (profile != null) profile.update(state);
        directory.reconcile(state);
        renderLists();
    };
    private LinearLayout bottomBar;
    private final HostCaptureService.SnapshotListener sharingListener =
            snapshot -> runOnUiThread(this::refreshSharingStatus);

    @Override
    protected void attachBaseContext(android.content.Context base) {
        super.attachBaseContext(AppLanguage.wrap(base));
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        diagnosticExport.restore(savedInstanceState);
        if (savedInstanceState != null) {
            page = pageFrom(savedInstanceState.getString(EXTRA_PAGE));
            shareState = savedInstanceState.getBundle(SHARE_STATE);
            personalShare = shareState != null && shareState.getBoolean(HostSharingPanel.EXTRA_PERSONAL_ASSISTANCE);
            deviceState.restore(savedInstanceState);
            waitingForLogin = savedInstanceState.getBoolean("openID");
        } else {
            page = pageFrom(destination(getIntent()));
            personalShare = SHARE.equals(page) && getIntent().getBooleanExtra(HostSharingPanel.EXTRA_PERSONAL_ASSISTANCE, false);
        }
        store = new DeviceRecordStore(this);
        directory = new DeviceDirectory(this, this::renderLists);
        lanDiscovery = new LanDiscovery(this, hosts -> {
            discoveredHosts = hosts;
            renderLists();
        });
        buildHomeUi();
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        String destination = destination(intent);
        if (destination == null) return;
        boolean personal = SHARE.equals(destination) && intent.getBooleanExtra(HostSharingPanel.EXTRA_PERSONAL_ASSISTANCE, false);
        boolean changed = personalShare != personal;
        personalShare = personal;
        if (changed && SHARE.equals(destination) && SHARE.equals(page)) renderPage();
        else selectPage(pageFrom(destination));
    }

    @Override
    protected void onSaveInstanceState(Bundle out) {
        super.onSaveInstanceState(out);
        diagnosticExport.saveState(out);
        out.putString(EXTRA_PAGE, page);
        if (sharing != null) {
            Bundle saved = new Bundle();
            sharing.save(saved);
            out.putBundle(SHARE_STATE, saved);
        }
        if (devices != null) devices.rememberScroll();
        deviceState.save(out);
        out.putBoolean("openID", waitingForLogin);
    }

    @Override
    public void onConfigurationChanged(Configuration configuration) {
        super.onConfigurationChanged(configuration);
        if (sharing != null) {
            shareState = new Bundle();
            sharing.save(shareState);
        }
        buildHomeUi();
    }

    @Override
    protected void onStart() {
        super.onStart();
        started = true;
        if (sharing != null) sharing.start();
        if (mutual != null) mutual.start();
        lanDiscovery.start();
        AccountManager.get(this).addListener(accountListener);
        renderLists();
        HostCaptureService.addListener(sharingListener);
        AndroidUpdater.maybeAutoCheckWhenIdle(this);
    }

    @Override
    protected void onResume() {
        super.onResume();
        resumed = true;
        if (sharing != null) sharing.resume();
        store.refresh();
        if (waitingForLogin) {
            waitingForLogin = false;
            if (AccountManager.get(this).signedIn() && DEVICES.equals(page)) connectById();
        }
        renderLists();
    }

    @Override
    protected void onPause() {
        resumed = false;
        if (sharing != null) sharing.pause();
        super.onPause();
    }

    @Override
    protected void onStop() {
        started = false;
        if (mutual != null) mutual.stop();
        if (sharing != null) sharing.stop();
        HostCaptureService.removeListener(sharingListener);
        AccountManager.get(this).removeListener(accountListener);
        directory.stop();
        lanDiscovery.stop();
        discoveredHosts = new ArrayList<>();
        super.onStop();
    }

    @SuppressWarnings("deprecation")
    @Override
    public void onBackPressed() {
        if (!DEVICES.equals(page)) {
            selectPage(DEVICES);
        } else {
            super.onBackPressed();
        }
    }

    private String pageFrom(String key) {
        if (MUTUAL.equals(key) || SETTINGS.equals(key) || SHARE.equals(key)) return key;
        return DEVICES;
    }

    private void buildHomeUi() {
        ui = new MobileUi(this);
        deviceActions = new DeviceActions(this, directory, store, ui);
        LinearLayout root = new LinearLayout(this) {
            @Override protected void onMeasure(int width, int height) {
                int room = MeasureSpec.getSize(height) - getPaddingTop() - getPaddingBottom();
                // A landscape IME can leave less than 140dp. Keep the search
                // field and one selectable result. Restore the tab bar on hide.
                boolean hide = devices != null && room < dp(290) && getPaddingBottom() > dp(85);
                navigation.setVisibility(hide ? GONE : VISIBLE);
                super.onMeasure(width, height);
            }
        };
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(ui.page);

        deviceContainer = new FrameLayout(this);
        root.addView(deviceContainer, new LinearLayout.LayoutParams(MATCH, 0, 1f));
        scroll = new ScrollView(this);
        scroll.setFillViewport(true);
        scroll.setClipToPadding(false);
        scroll.setVerticalScrollBarEnabled(false);
        root.addView(scroll, new LinearLayout.LayoutParams(MATCH, 0, 1f));

        View separator = new View(this);
        separator.setBackgroundColor(ui.line);
        root.addView(separator, new LinearLayout.LayoutParams(MATCH, dp(1)));
        navigation = new FrameLayout(this);
        root.addView(navigation, new LinearLayout.LayoutParams(MATCH, WRAP));
        ui.applySystemInsets(root, ui.page, ui.surface);
        setContentView(root);
        renderPage();
    }

    private void selectPage(String key) {
        if (key.equals(page)) return;
        InputMethodManager keyboard = getSystemService(InputMethodManager.class);
        if (keyboard != null) keyboard.hideSoftInputFromWindow(scroll.getWindowToken(), 0);
        if (!SHARE.equals(key)) personalShare = false;
        page = key;
        renderPage();
    }

    private void renderPage() {
        if (sharing != null) {
            sharing.stop();
            sharing = null;
        }
        if (devices != null) devices.rememberScroll();
        devices = null;
        deviceContainer.removeAllViews();
        deviceContainer.setVisibility(DEVICES.equals(page) ? View.VISIBLE : View.GONE);
        scroll.setVisibility(DEVICES.equals(page) ? View.GONE : View.VISIBLE);
        if (mutual != null) mutual.stop();
        mutual = null;
        profile = null;
        scroll.removeAllViews();
        navigation.removeAllViews();

        LinearLayout content = ui.vertical();
        content.setPadding(dp(20), 0, dp(20), dp(22));
        content.setFocusableInTouchMode(true);
        int screenWidth = getResources().getConfiguration().screenWidthDp;
        scroll.addView(content, new ScrollView.LayoutParams(screenWidth > 640 ? dp(640) : MATCH,
                WRAP, Gravity.CENTER_HORIZONTAL));

        LinearLayout header = ui.brandHeader();
        if (DEVICES.equals(page)) {
            devices = new DevicePage(this, deviceState, ui, directory, deviceActions, store, deviceContainer);
        } else if (SHARE.equals(page)) {
            content.addView(header);
            sharing = new HostSharingPanel(this, personalShare, shareState);
            shareState = null;
            sharing.mount(content, ui);
            if (started) sharing.start();
            if (resumed) sharing.resume();
        } else if (MUTUAL.equals(page)) {
            content.addView(header);
            mutual = new MutualPage(this, ui, content);
            if (started) mutual.start();
        } else {
            content.addView(header);
            buildSettingsPage(content);
        }

        bottomBar = ui.bar(page, this::selectPage);
        navigation.addView(bottomBar, new FrameLayout.LayoutParams(MATCH, WRAP));
        refreshSharingStatus();
        renderLists();
        if (devices == null) content.requestFocus();
        scroll.scrollTo(0, 0);
    }

    private void refreshSharingStatus() {
        if (bottomBar != null) ui.showSharingStatus(bottomBar, HostCaptureService.isSharingActive());
    }

    private void buildSettingsPage(LinearLayout content) {
        addSpaced(content, pageHeading(getString(R.string.workspace_me)), 8);
        profile = new ProfileCard(this, ui);
        addSpaced(content, profile, 12);
        addSpaced(content, sectionTitle(getString(R.string.profile_network)), 18);

        LinearLayout network = group();
        addRow(network, detailRow(Icon.SERVER, getString(R.string.profile_advanced), getString(R.string.profile_manual),
                ui.muted, Icon.CHEVRON, v -> startActivity(new Intent(this, local.quietdesk.mobile.storage.RelaySettingsActivity.class))));
        addRow(network, detailRow(Icon.NETWORK, getString(R.string.settings_proxy), getString(R.string.settings_proxy_hint),
                ui.muted, Icon.CHEVRON, v -> local.quietdesk.mobile.storage.OutboundProxySettings.show(this)));
        addRow(network, detailRow(Icon.MAPPING, getString(R.string.settings_mapping), getString(R.string.settings_mapping_hint),
                ui.muted, Icon.CHEVRON, v -> NetworkTunnelDialogs.showPortMappingDialog(this, store)));
        addSpaced(content, network, 8);

        addSpaced(content, sectionTitle(getString(R.string.profile_preferences)), 18);
        LinearLayout app = group();
        addRow(app, detailRow(Icon.SETTINGS, getString(R.string.input_preferences), getString(R.string.input_default),
                ui.muted, Icon.CHEVRON, v -> local.quietdesk.mobile.session.InputPreferences.show(this, ui)));
        addRow(app, detailRow(Icon.SETTINGS, getString(R.string.language), null, ui.muted, Icon.CHEVRON,
                v -> showLanguageOptions()));
        addRow(app, detailRow(Icon.UPDATE, getString(R.string.settings_update), null,
                ui.muted, Icon.CHEVRON, v -> AndroidUpdater.showUpdateDialog(this)));
        addRow(app, detailRow(Icon.HELP, getString(R.string.settings_diagnostics), null, ui.muted, Icon.CHEVRON,
                v -> diagnosticExport.preview(this)));
        addSpaced(content, app, 8);
    }

    @SuppressWarnings("deprecation")
    private void showLanguageOptions() {
        String[] tags = {"", "zh-CN", "en"};
        String selected = AppLanguage.choice(this);
        int checked = java.util.Arrays.asList(tags).indexOf(selected);
        ui.alert().setTitle(R.string.language)
                .setSingleChoiceItems(new String[]{getString(R.string.system_language), getString(R.string.dialogs_language_zh), getString(R.string.dialogs_language_en)},
                        checked, (dialog, position) -> {
                            dialog.dismiss();
                            if (!tags[position].equals(selected)) {
                                AppLanguage.set(this, tags[position]);
                                if (android.os.Build.VERSION.SDK_INT < 33) recreate();
                            }
                        }).setNegativeButton(R.string.cancel, null).show();
    }

    void pasteInvitation() {
        showInvitationDialog(invitation -> showImportedConnection(invitation, getString(R.string.import_invite)));
    }

    void connectionHelp() {
        ui.alert().setTitle(R.string.how_connect).setMessage(R.string.connect_instructions)
                .setPositiveButton(R.string.done, null).show();
    }

    void connectById() {
        if (!AccountManager.get(this).signedIn()) {
            waitingForLogin = true;
            startActivity(new Intent(this, AccountActivity.class));
            return;
        }
        String reason = idConnectUnavailable();
        if (reason.isEmpty()) showIDConnect(0, null, ConnectionMode.DESKTOP);
        else Toast.makeText(this, reason, Toast.LENGTH_LONG).show();
    }

    void startQrScan() {
        startActivityForResult(new Intent(this, QrScannerActivity.class), REQ_QR_SCAN);
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(requestCode, permissions, results);
        if (sharing != null) sharing.onRequestPermissionsResult(requestCode, results);
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (sharing != null) sharing.onActivityResult(requestCode, resultCode, data);
        if (diagnosticExport.result(this, requestCode, resultCode, data) || requestCode != REQ_QR_SCAN) return;
        if (resultCode == QrScannerActivity.RESULT_MANUAL_ENTRY) {
            openManualEditor();
        } else if (resultCode == RESULT_OK && data != null) {
            String accountLink = data.getStringExtra(QrScannerActivity.EXTRA_ACCOUNT_LINK);
            if (accountLink != null) {
                startActivity(new Intent(this, AccountActivity.class).putExtra(AccountActivity.EXTRA_LOGIN_LINK, accountLink));
                return;
            }
            showImportedConnection(new Invitation(
                    data.getStringExtra(QrScannerActivity.EXTRA_ADDRESS),
                    data.getIntExtra(QrScannerActivity.EXTRA_PORT, 5908),
                    data.getStringExtra(QrScannerActivity.EXTRA_CODE)), getString(R.string.dialogs_qr));
        }
    }

    private void renderLists() {
        if (devices != null) devices.update(discoveredHosts);
    }

    boolean isNearby(LanDiscovery.DiscoveredHost host) {
        return discoveredHosts.stream().anyMatch(item -> item.key().equals(host.key()) &&
                item.host.equals(host.host) && item.port == host.port);
    }

    void saveNearby(LanDiscovery.DiscoveredHost host) {
        if (isNearby(host)) showConnectionEditor(null, host.serviceName, host.host, host.port, "", false, "",
                host.deviceId, "direct", "", host.deviceId);
    }

    void editConnection(DeviceRecord record) {
        if (store.findById(record.id) == null) return;
        String code = store.secrets.loadPairingCode(record.id);
        showConnectionEditor(record.id, record.name, record.address, record.port, code, record.tcpOnly,
                record.wolMac, record.remoteDeviceId, record.relayStrategy, record.relayEndpoint,
                record.relayDeviceId.isEmpty() ? record.remoteDeviceId : record.relayDeviceId);
    }

    private LinearLayout detailRow(Icon icon, String title, String subtitle, int subtitleColor,
                                   Icon tail, View.OnClickListener action) {
        LinearLayout row = ui.horizontal();
        row.setMinimumHeight(dp(66));
        row.setPaddingRelative(dp(12), dp(10), dp(12), dp(10));
        row.setBackground(ui.ripple(Color.TRANSPARENT, 0, Color.TRANSPARENT));
        if (icon != null) {
            ImageView mark = ui.iconView(icon, 20, ui.brand);
            mark.setBackground(ui.background(ui.tint, 10, Color.TRANSPARENT));
            LinearLayout.LayoutParams box = new LinearLayout.LayoutParams(dp(38), dp(38));
            box.setMarginEnd(dp(11));
            row.addView(mark, box);
        }
        LinearLayout copy = ui.vertical();
        copy.addView(ui.text(title, 15, ui.text, true), new LinearLayout.LayoutParams(MATCH, WRAP));
        if (subtitle != null) addSpaced(copy, ui.text(subtitle, 12, subtitleColor, false), 4);
        row.addView(copy, new LinearLayout.LayoutParams(0, WRAP, 1f));
        if (tail != null) {
            LinearLayout.LayoutParams tailParams = new LinearLayout.LayoutParams(dp(18), dp(18));
            tailParams.setMarginStart(dp(5));
            row.addView(ui.iconView(tail, 17, ui.muted), tailParams);
        }
        makeButton(row, subtitle == null ? title : title + "，" + subtitle);
        row.setOnClickListener(action);
        return row;
    }

    private void makeButton(View view, String label) {
        view.setFocusable(true);
        view.setContentDescription(label);
        view.setAccessibilityDelegate(new View.AccessibilityDelegate() {
            @Override
            public void onInitializeAccessibilityNodeInfo(View host, AccessibilityNodeInfo info) {
                super.onInitializeAccessibilityNodeInfo(host, info);
                info.setClassName(Button.class.getName());
            }
        });
    }

    private TextView pageHeading(String value) {
        TextView title = ui.text(value, 32, ui.text, true);
        title.setAccessibilityHeading(true);
        return title;
    }

    private TextView sectionTitle(String value) {
        TextView title = ui.text(value, 17, ui.text, true);
        title.setPaddingRelative(dp(4), 0, 0, 0);
        title.setAccessibilityHeading(true);
        return title;
    }

    private Button inlineButton(String label, Icon icon) {
        Button result = ui.button(label, false);
        result.setTextColor(ui.brand);
        result.setTextSize(13);
        result.setBackground(ui.ripple(Color.TRANSPARENT, 10, Color.TRANSPARENT));
        if (icon != null) {
            result.setCompoundDrawablesRelativeWithIntrinsicBounds(null, null, ui.icon(icon, 14, ui.brand), null);
            result.setCompoundDrawablePadding(dp(4));
        }
        return result;
    }

    private LinearLayout group() {
        LinearLayout result = ui.vertical();
        result.setBackground(ui.background(ui.surface, 17, ui.line));
        result.setClipToOutline(true);
        return result;
    }

    private void addRow(LinearLayout group, View row) {
        if (group.getChildCount() != 0) {
            View divider = new View(this);
            divider.setBackgroundColor(ui.line);
            group.addView(divider, new LinearLayout.LayoutParams(MATCH, dp(1)));
        }
        group.addView(row, new LinearLayout.LayoutParams(MATCH, WRAP));
    }

    private void addSpaced(LinearLayout parent, View view, int margin) {
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(MATCH, WRAP);
        params.topMargin = dp(margin);
        parent.addView(view, params);
    }

    private static TextWatcher onTextChanged(Runnable listener) {
        return new TextWatcher() {
            @Override public void beforeTextChanged(CharSequence s, int start, int count, int after) {}
            @Override public void onTextChanged(CharSequence s, int start, int before, int count) {}
            @Override public void afterTextChanged(Editable text) { listener.run(); }
        };
    }

    void launchSession(DeviceRecord rec, ConnectionMode mode) {
        if (AccountAddress.hasPrefix(rec.address)) {
            try {
                int nid = AccountAddress.deviceId(rec.address);
                if (accountDevice(nid) != null) {
                    DeviceRoute route = DeviceRoute.of(AccountManager.get(this).state(), requireConnectableAccountDevice(nid));
                    deviceActions.connect(new DeviceActions.Entry(rec.displayTitle(), rec.endpointLabel(), route, rec, null), mode);
                } else {
                    launchSavedID(rec, nid, mode);
                }
            } catch (IllegalArgumentException error) {
                Toast.makeText(this, error.getMessage(), Toast.LENGTH_LONG).show();
            }
            return;
        }
        if (!rec.requestApproval && store.secrets.loadPairingCode(rec.id) == null) {
            Toast.makeText(this, getString(R.string.dialogs_pair_missing), Toast.LENGTH_LONG).show();
            return;
        }
        Intent intent = mode.apply(new Intent(this, SessionActivity.class)).putExtra(SessionActivity.EXTRA_RECORD_ID, rec.id);
        startActivity(intent);
        overridePendingTransition(R.anim.qd_sheet_in, R.anim.qd_route_hold);
    }

    private JSONObject accountDevice(int nid) {
        JSONObject state = AccountManager.get(this).state();
        JSONArray devices = state.optJSONArray("devices");
        if (devices != null) for (int index = 0; index < devices.length(); index++) {
            JSONObject peer = devices.optJSONObject(index);
            if (peer != null && !peer.optBoolean("self") && peer.optInt("nid") == nid) return peer;
        }
        return null;
    }

    private JSONObject requireConnectableAccountDevice(int nid) {
        if (!AccountManager.get(this).signedIn()) throw new IllegalArgumentException(getString(R.string.dialogs_sign_in));
        JSONObject peer = accountDevice(nid);
        if (peer == null) throw new IllegalArgumentException(getString(R.string.dialogs_id_required));
        String status = peer.optString("status");
        if ("connectable".equals(status)) return peer;
        throw new IllegalArgumentException("needsUpgrade".equals(status)
                ? getString(R.string.dialogs_peer_update) : AccountActivity.deviceStatus(peer));
    }

    private String idConnectUnavailable() {
        AccountManager account = AccountManager.get(this);
        if (!account.signedIn()) return getString(R.string.device_account_login);
        JSONObject server = account.state().optJSONObject("server");
        JSONObject features = server == null ? null : server.optJSONObject("features");
        return features != null && features.optBoolean("idConnect") ? "" : getString(R.string.device_id_not_enabled);
    }

    private void launchSavedID(DeviceRecord record, int nid, ConnectionMode mode) {
        String unavailable = idConnectUnavailable();
        if (!unavailable.isEmpty()) throw new IllegalArgumentException(unavailable);
        JSONObject owner = AccountManager.get(this).state().optJSONObject("account");
        if (owner != null && store.secrets.loadIDApproval(record.id, nid, owner.optString("id")) != null) {
            SessionActivity.launchAccount(this, nid, record.displayTitle(), record.id, null, mode);
        } else {
            showIDConnect(nid, record, mode);
        }
    }

    private void showIDConnect(int initialNid, DeviceRecord record, ConnectionMode mode) {
        LinearLayout content = ui.vertical();
        content.setPadding(dp(24), dp(12), dp(24), dp(8));
        EditText nid = ui.input(getString(R.string.roster_device_input), initialNid == 0 ? "" : String.valueOf(initialNid), InputType.TYPE_CLASS_PHONE);
        EditText secret = ui.input(getString(R.string.dialogs_code_hint), "", InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
        secret.setSaveEnabled(false);
        if (android.os.Build.VERSION.SDK_INT >= 26) secret.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        content.addView(field(getString(R.string.roster_device), nid));
        addSpaced(content, field(getString(R.string.dialogs_code), secret), 8);
        android.widget.Switch apps = ui.applicationOnlySwitch(mode == ConnectionMode.APPLICATIONS);
        if (mode == ConnectionMode.DESKTOP) addSpaced(content, apps, 8);
        CheckBox save = new CheckBox(this);
        save.setText(getString(R.string.dialogs_save_device));
        save.setChecked(record != null);
        addSpaced(content, save, 8);
        AlertDialog dialog = MobileUi.alert(this).setTitle(getString(R.string.connect_id)).setView(content)
                .setNegativeButton(getString(R.string.cancel), null).setPositiveButton(getString(R.string.connect), null).create();
        dialog.setOnDismissListener(ignored -> secret.getText().clear());
        dialog.setOnShowListener(ignored -> dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(view -> {
            String unavailable = idConnectUnavailable();
            if (!unavailable.isEmpty()) {
                nid.setError(unavailable);
                return;
            }
            int parsed = AccountAddress.deviceId("qd:" + nid.getText().toString().trim());
            if (parsed == 0) {
                nid.setError(getString(R.string.dialogs_invalid_id));
                return;
            }
            String input = secret.getText().toString();
            if (input.trim().isEmpty() && accountDevice(parsed) == null) {
                secret.setError(getString(R.string.dialogs_missing_code));
                return;
            }
            try {
                String name = record == null ? "qd:" + parsed : record.displayTitle();
                String recordId = null;
                if (save.isChecked()) recordId = store.saveAccount(record == null ? null : record.id, parsed, name, record != null && record.tcpOnly).id;
                dialog.dismiss();
                SessionActivity.launchAccount(this, parsed, name, recordId, input.isEmpty() ? null : input, apps.isChecked() ? ConnectionMode.APPLICATIONS : mode);
                renderLists();
            } catch (Exception error) {
                nid.setError(getString(R.string.dialogs_save_error));
            }
        }));
        dialog.show();
    }

    void triggerWakeOnLan(DeviceRecord rec) {
        new Thread(() -> {
            try {
                List<String> sent = WakeOnLan.send(rec.wolMac, 9);
                runOnUiThread(() -> Toast.makeText(
                        this,
                        getString(R.string.dialogs_wake_sent, String.join(getString(R.string.dialogs_list_separator), sent)),
                        Toast.LENGTH_LONG).show());
            } catch (Exception e) {
                runOnUiThread(() -> Toast.makeText(
                        this,
                        getString(R.string.dialogs_wake_failed, e.getMessage()),
                        Toast.LENGTH_LONG).show());
            }
        }, "quietdesk-wol").start();
    }

    void confirmDelete(DeviceRecord rec) {
        ui.alert()
                .setTitle(R.string.device_delete)
                .setMessage(getString(R.string.device_delete_hint, rec.displayTitle()))
                .setPositiveButton(R.string.device_deleted, (d, w) -> {
                    store.remove(rec.id);
                    renderLists();
                })
                .setNegativeButton(getString(R.string.cancel), null)
                .show();
    }

    void openManualEditor() {
        showConnectionEditor(null, "", "", 5908, "", false, "", "", "direct", "", "");
    }

    private void showImportedConnection(Invitation invitation, String source) {
        showConnectionEditor(null, invitation.address, invitation.address, invitation.port, invitation.code,
                false, "", "", "direct", "", "", source);
    }

    private void showInvitationDialog(Consumer<Invitation> onImport) {
        LinearLayout form = ui.vertical();
        form.setPadding(dp(20), dp(8), dp(20), dp(12));
        EditText input = ui.input("quietdesk://…", "", InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI
                | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        input.setSaveEnabled(false);
        input.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        addSpaced(form, field(getString(R.string.invite_contents), input), 6);

        Button paste = inlineButton(getString(R.string.paste_clipboard), Icon.CLIPBOARD);
        paste.setOnClickListener(view -> {
            android.content.ClipboardManager clipboard = getSystemService(android.content.ClipboardManager.class);
            android.content.ClipData clip = clipboard == null ? null : clipboard.getPrimaryClip();
            CharSequence text = clip == null || clip.getItemCount() == 0 ? null : clip.getItemAt(0).getText();
            if (text == null || text.length() == 0) {
                input.setError(getString(R.string.clipboard_empty));
            } else {
                input.setText(text);
                input.setSelection(input.length());
            }
        });
        addSpaced(form, paste, 3);

        AlertDialog dialog = ui.alert()
                .setTitle(getString(R.string.paste_connection_invite))
                .setView(form)
                .setPositiveButton(getString(R.string.import_action), null)
                .setNegativeButton(getString(R.string.cancel), null)
                .create();
        dialog.setOnShowListener(ignored -> dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(view -> {
            Invitation invitation;
            try {
                JSONObject parsed = new JSONObject(NativeBridge.parseInvitation(input.getText().toString()));
                if (!parsed.optBoolean("ok")) {
                    input.setError(getString(R.string.invite_invalid));
                    return;
                }
                invitation = new Invitation(parsed.getString("address"), parsed.getInt("port"), parsed.getString("code"));
            } catch (Exception error) {
                input.setError(getString(R.string.invite_unreadable));
                return;
            }
            dialog.dismiss();
            onImport.accept(invitation);
        }));
        dialog.show();
    }

    private void showConnectionEditor(
            String editingId,
            String initialName,
            String initialAddress,
            int initialPort,
            String initialCode,
            boolean initialTcpOnly,
            String initialWolMac,
            String remoteDeviceId,
            String initialRelayStrategy,
            String initialRelayEndpoint,
            String initialRelayDeviceId) {
        showConnectionEditor(editingId, initialName, initialAddress, initialPort, initialCode, initialTcpOnly,
                initialWolMac, remoteDeviceId, initialRelayStrategy, initialRelayEndpoint, initialRelayDeviceId, null);
    }

    private void showConnectionEditor(
            String editingId,
            String initialName,
            String initialAddress,
            int initialPort,
            String initialCode,
            boolean initialTcpOnly,
            String initialWolMac,
            String remoteDeviceId,
            String initialRelayStrategy,
            String initialRelayEndpoint,
            String initialRelayDeviceId,
            String importedFrom) {
        int theme = ui.dark ? android.R.style.Theme_DeviceDefault_NoActionBar : android.R.style.Theme_DeviceDefault_Light_NoActionBar;
        Dialog dialog = new Dialog(this, theme);
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE);

        LinearLayout root = ui.vertical();
        root.setBackgroundColor(ui.page);
        root.setFocusableInTouchMode(true);
        LinearLayout toolbar = ui.horizontal();
        toolbar.setPadding(dp(12), 0, dp(12), 0);
        toolbar.setMinimumHeight(dp(54));
        ImageView back = ui.iconButton(Icon.BACK, getString(R.string.return_action));
        back.setOnClickListener(view -> dialog.dismiss());
        toolbar.addView(back, new LinearLayout.LayoutParams(dp(48), dp(48)));
        toolbar.addView(new View(this), new LinearLayout.LayoutParams(0, 0, 1f));

        ImageView importInvite = ui.iconButton(Icon.CLIPBOARD, getString(R.string.import_invite));
        toolbar.addView(importInvite, new LinearLayout.LayoutParams(dp(48), dp(48)));
        root.addView(toolbar, new LinearLayout.LayoutParams(MATCH, WRAP));

        ScrollView formScroll = new ScrollView(this);
        formScroll.setVerticalScrollBarEnabled(false);
        formScroll.setFillViewport(true);
        LinearLayout form = ui.vertical();
        form.setPadding(dp(20), dp(9), dp(20), dp(20));
        int screenWidth = getResources().getConfiguration().screenWidthDp;
        formScroll.addView(form, new ScrollView.LayoutParams(screenWidth > 580 ? dp(580) : MATCH,
                WRAP, Gravity.CENTER_HORIZONTAL));
        root.addView(formScroll, new LinearLayout.LayoutParams(MATCH, 0, 1f));

        String title = importedFrom != null ? getString(R.string.confirm_connection) : editingId == null ? getString(R.string.new_connection) : getString(R.string.edit_connection);
        form.addView(pageHeading(title), new LinearLayout.LayoutParams(MATCH, WRAP));
        if (importedFrom != null) {
            LinearLayout imported = ui.horizontal();
            LinearLayout.LayoutParams mark = new LinearLayout.LayoutParams(dp(17), dp(17));
            mark.setMarginEnd(dp(7));
            imported.addView(ui.iconView(Icon.CHECK, 17, ui.success), mark);
            imported.addView(ui.text(getString(R.string.dialogs_imported, importedFrom), 13, ui.success, false));
            addSpaced(form, imported, 14);
        }

        EditText name = ui.input(getString(R.string.device_name_example), orEmpty(initialName),
                InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_CAP_SENTENCES);
        addSpaced(form, field(getString(R.string.device_name_optional), name), 19);

        EditText address = ui.input(getString(R.string.address_hint), orEmpty(initialAddress),
                InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        EditText port = ui.input("5908", String.valueOf(initialPort > 0 ? initialPort : 5908), InputType.TYPE_CLASS_NUMBER);

        boolean stackAddress = getResources().getConfiguration().fontScale > 1.3f;
        LinearLayout target = stackAddress ? ui.vertical() : ui.horizontal();
        target.setGravity(Gravity.TOP);
        View addressField = field(getString(R.string.host_address), address);
        View portField = field(getString(R.string.port), port);
        if (stackAddress) {
            target.addView(addressField, new LinearLayout.LayoutParams(MATCH, WRAP));
            addSpaced(target, portField, 8);
        } else {
            LinearLayout.LayoutParams addressWidth = new LinearLayout.LayoutParams(0, WRAP, 1f);
            addressWidth.setMarginEnd(dp(8));
            target.addView(addressField, addressWidth);
            target.addView(portField, new LinearLayout.LayoutParams(dp(84), WRAP));
        }
        addSpaced(form, target, 12);

        EditText code = ui.input(getString(R.string.code_hint), orEmpty(initialCode),
                InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
        code.setSaveEnabled(false);
        code.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        code.setPaddingRelative(dp(12), dp(9), dp(50), dp(9));

        FrameLayout codeRow = new FrameLayout(this);
        codeRow.addView(code, new FrameLayout.LayoutParams(MATCH, WRAP));
        ImageView reveal = ui.iconButton(Icon.EYE, getString(R.string.show_pairing_code));
        reveal.setOnClickListener(view -> {
            boolean hidden = code.getTransformationMethod() instanceof PasswordTransformationMethod;
            int selection = code.getSelectionEnd();
            code.setTransformationMethod(hidden ? null : PasswordTransformationMethod.getInstance());
            if (selection >= 0) code.setSelection(selection);
            reveal.setContentDescription(hidden ? getString(R.string.hide_pairing_code) : getString(R.string.show_pairing_code));
            reveal.setImageDrawable(ui.icon(hidden ? Icon.EYE_OFF : Icon.EYE, 20, ui.brand));
        });
        codeRow.addView(reveal, new FrameLayout.LayoutParams(dp(48), dp(48), Gravity.END | Gravity.CENTER_VERTICAL));
        View codeField = field(getString(R.string.pairing_code_optional), code, codeRow);
        View codeHint = ui.text(getString(R.string.approval_hint), 12, ui.muted, false);
        View accountHint = ui.text(getString(R.string.account_route_hint), 12, ui.muted, false);
        addSpaced(form, codeField, 12);
        addSpaced(form, codeHint, 4);
        addSpaced(form, accountHint, 4);
        CheckBox resetApproval = new CheckBox(this);
        if (editingId != null && store.secrets.loadApprovedConnection(editingId) != null) {
            resetApproval.setText(getString(R.string.renew_approval));
            resetApproval.setTextColor(ui.text);
            addSpaced(form, resetApproval, 5);
        }

        importInvite.setOnClickListener(view -> showInvitationDialog(invitation -> {
            address.setText(invitation.address);
            port.setText(String.valueOf(invitation.port));
            code.setText(invitation.code);
            code.setTransformationMethod(PasswordTransformationMethod.getInstance());
            reveal.setContentDescription(getString(R.string.show_pairing_code));
            reveal.setImageDrawable(ui.icon(Icon.EYE, 20, ui.brand));
            if (name.getText().toString().trim().isEmpty()) name.setText(invitation.address);
        }));

        String[] strategies = {"direct", "automatic", "relay"};
        String[] strategyLabels = {getString(R.string.dialogs_direct), getString(R.string.dialogs_auto), getString(R.string.dialogs_relay)};
        int[] selectedStrategy = {"automatic".equals(initialRelayStrategy) ? 1
                : "relay".equals(initialRelayStrategy) ? 2 : 0};

        LinearLayout advanced = ui.vertical();
        android.widget.Switch apps = ui.applicationOnlySwitch(false);
        addSpaced(advanced, apps, 8);
        boolean[] advancedOpen = {selectedStrategy[0] != 0};
        LinearLayout advancedGroup = group();
        LinearLayout advancedHeader = detailRow(null, getString(R.string.device_advanced), getString(R.string.device_advanced_hint),
                ui.muted, null, view -> {});
        ImageView disclosure = ui.iconView(Icon.CHEVRON, 16, ui.muted);
        advancedHeader.addView(disclosure, new LinearLayout.LayoutParams(dp(22), dp(22)));
        advancedHeader.setSelected(advancedOpen[0]);
        disclosure.setRotation(advancedOpen[0] ? -90 : 90);
        advancedHeader.setOnClickListener(view -> {
            boolean open = advancedOpen[0] = !advancedOpen[0];
            advanced.setVisibility(open ? View.VISIBLE : View.GONE);
            disclosure.setRotation(open ? -90 : 90);
            view.setSelected(open);
        });
        addRow(advancedGroup, advancedHeader);
        addSpaced(form, advancedGroup, 15);
        form.addView(advanced, new LinearLayout.LayoutParams(MATCH, WRAP));

        Button strategy = ui.button(strategyLabels[selectedStrategy[0]], false);
        strategy.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
        strategy.setCompoundDrawablesRelativeWithIntrinsicBounds(null, null, ui.icon(Icon.CHEVRON, 16, ui.muted), null);
        addSpaced(advanced, labeledControl(getString(R.string.dialogs_strategy), strategy), 13);

        List<RelayNodeStore.RelayNode> nodes = store.relays.selectableNodes();
        String relayAddress = orEmpty(initialRelayEndpoint);
        DeviceRecord prior = store.findById(editingId);
        String[] selectedAccountRelayID = {prior == null ? "" : prior.accountRelayID};
        if (relayAddress.isEmpty() && !nodes.isEmpty()) {
            relayAddress = nodes.get(0).endpoint;
            selectedAccountRelayID[0] = nodes.get(0).accountRelayID;
        }

        LinearLayout relay = ui.vertical();
        EditText relayEndpoint = ui.input(getString(R.string.dialogs_endpoint), relayAddress,
                InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        addSpaced(relay, field(getString(R.string.dialogs_address), relayEndpoint), 12);
        TextView relaySource = ui.text("", 13, ui.muted, false);
        Runnable showSource = () -> relaySource.setText(selectedAccountRelayID[0].isEmpty()
                ? R.string.relay_local : R.string.relay_account);
        showSource.run();
        addSpaced(relay, relaySource, 4);
        relayEndpoint.addTextChangedListener(onTextChanged(() -> {
            selectedAccountRelayID[0] = "";
            showSource.run();
        }));
        if (!nodes.isEmpty()) {
            Button chooseNode = inlineButton(getString(R.string.dialogs_saved_relays), Icon.CHEVRON);
            chooseNode.setOnClickListener(view -> {
                String[] items = new String[nodes.size()];
                for (int index = 0; index < nodes.size(); index++) items[index] = nodes.get(index).displayTitle();
                ui.alert().setTitle(getString(R.string.dialogs_choose_relay)).setItems(items,
                        (ignored, which) -> {
                            RelayNodeStore.RelayNode selected = nodes.get(which);
                            relayEndpoint.setText(selected.endpoint);
                            selectedAccountRelayID[0] = selected.accountRelayID;
                            showSource.run();
                        }).show();
            });
            addSpaced(relay, chooseNode, 3);
        }
        EditText relayDevice = ui.input(getString(R.string.dialogs_uuid_hint), orEmpty(initialRelayDeviceId),
                InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        addSpaced(relay, field(getString(R.string.dialogs_uuid), relayDevice), 8);
        advanced.addView(relay, new LinearLayout.LayoutParams(MATCH, WRAP));

        Runnable showRouteFields = () -> {
            boolean accountAddress = AccountAddress.hasPrefix(address.getText().toString());
            relay.setVisibility(selectedStrategy[0] == 0 ? View.GONE : View.VISIBLE);
            target.setVisibility(!accountAddress && selectedStrategy[0] == 2 ? View.GONE : View.VISIBLE);
            portField.setVisibility(accountAddress ? View.GONE : View.VISIBLE);
            codeField.setVisibility(accountAddress ? View.GONE : View.VISIBLE);
            codeHint.setVisibility(accountAddress ? View.GONE : View.VISIBLE);
            resetApproval.setVisibility(accountAddress ? View.GONE : View.VISIBLE);
            accountHint.setVisibility(accountAddress ? View.VISIBLE : View.GONE);
            advancedGroup.setVisibility(accountAddress ? View.GONE : View.VISIBLE);
            advanced.setVisibility(!accountAddress && advancedOpen[0] ? View.VISIBLE : View.GONE);
        };
        showRouteFields.run();
        address.addTextChangedListener(onTextChanged(showRouteFields));
        strategy.setOnClickListener(view -> ui.alert().setTitle(getString(R.string.dialogs_strategy))
                .setSingleChoiceItems(strategyLabels, selectedStrategy[0], (choice, which) -> {
                    selectedStrategy[0] = which;
                    strategy.setText(strategyLabels[which]);
                    showRouteFields.run();
                    choice.dismiss();
                }).show());

        LinearLayout tcpGroup = group();
        CheckBox tcpOnly = new CheckBox(this);
        tcpOnly.setText(getString(R.string.dialogs_tcp));
        tcpOnly.setTextColor(ui.text);
        tcpOnly.setButtonTintList(new ColorStateList(new int[][]{{android.R.attr.state_checked}, {}},
                new int[]{ui.brand, ui.muted}));
        tcpOnly.setChecked(initialTcpOnly);
        tcpOnly.setMinHeight(dp(48));
        tcpOnly.setPaddingRelative(dp(8), 0, dp(8), 0);
        tcpGroup.addView(tcpOnly, new LinearLayout.LayoutParams(MATCH, WRAP));
        addSpaced(advanced, tcpGroup, 12);

        EditText wol = ui.input("AA:BB:CC:DD:EE:FF", orEmpty(initialWolMac),
                InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        addSpaced(advanced, field(getString(R.string.dialogs_wake_address), wol), 12);
        TextView error = ui.text("", 13, ui.danger, true);
        error.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        error.setVisibility(View.GONE);
        addSpaced(form, error, 12);

        LinearLayout footer = ui.vertical();
        footer.setBackgroundColor(ui.page);
        footer.setPadding(dp(20), dp(8), dp(20), dp(15));
        Button save = ui.button(getString(R.string.save_connect), true);
        footer.addView(save, new LinearLayout.LayoutParams(MATCH, WRAP));
        root.addView(footer, new LinearLayout.LayoutParams(MATCH, WRAP));
        save.setOnClickListener(view -> {
            error.setVisibility(View.GONE);
            try {
                String targetAddress = address.getText().toString();
                if (AccountAddress.hasPrefix(targetAddress)) {
                    int nid = AccountAddress.deviceId(targetAddress);
                    if (nid == 0) throw new IllegalArgumentException(getString(R.string.dialogs_invalid_id));
                    JSONObject peer = accountDevice(nid);
                    if (peer != null) requireConnectableAccountDevice(nid);
                    else if (!idConnectUnavailable().isEmpty()) throw new IllegalArgumentException(idConnectUnavailable());
                    String requestedName = name.getText().toString().trim();
                    DeviceRecord saved = store.saveAccount(editingId, nid,
                            requestedName.isEmpty() && peer != null ? peer.optString("name") : requestedName,
                            tcpOnly.isChecked());
                    dialog.dismiss();
                    renderLists();
                    launchSession(saved, apps.isChecked() ? ConnectionMode.APPLICATIONS : ConnectionMode.DESKTOP);
                    return;
                }
                String rawPort = port.getText().toString().trim();
                int parsedPort = rawPort.isEmpty() ? 5908 : Integer.parseInt(rawPort);
                DeviceRecord saved = store.upsert(editingId, name.getText().toString(), targetAddress,
                        parsedPort, code.getText().toString(), tcpOnly.isChecked(), wol.getText().toString(),
                        remoteDeviceId, strategies[selectedStrategy[0]], relayEndpoint.getText().toString(),
                        relayDevice.getText().toString(), resetApproval.isChecked(), selectedAccountRelayID[0]);
                dialog.dismiss();
                renderLists();
                launchSession(saved, apps.isChecked() ? ConnectionMode.APPLICATIONS : ConnectionMode.DESKTOP);
                return;
            } catch (NumberFormatException invalidPort) {
                error.setText(getString(R.string.dialogs_invalid_port));
            } catch (Exception invalidRecord) {
                error.setText(invalidRecord.getMessage() == null ? getString(R.string.save_failed) : invalidRecord.getMessage());
            }
            error.setVisibility(View.VISIBLE);
            formScroll.post(() -> formScroll.smoothScrollTo(0, error.getBottom()));
        });

        dialog.setContentView(root);
        Window window = dialog.getWindow();
        if (window != null) {
            ui.applySystemInsets(root, window, ui.page, ui.page);
            window.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_STATE_ALWAYS_HIDDEN
                    | WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE);
        }
        root.requestFocus();
        dialog.show();
        if (window != null) window.setLayout(MATCH, MATCH);
    }

    private LinearLayout field(String label, EditText input) {
        return field(label, input, input);
    }

    private LinearLayout field(String label, EditText input, View content) {
        input.setId(View.generateViewId());
        LinearLayout group = labeledControl(label, content);
        group.getChildAt(0).setLabelFor(input.getId());
        return group;
    }

    private LinearLayout labeledControl(String label, View control) {
        LinearLayout container = ui.vertical();
        container.addView(ui.text(label, 13, ui.text, true), new LinearLayout.LayoutParams(MATCH, WRAP));
        addSpaced(container, control, 6);
        return container;
    }

    private static String orEmpty(String value) {
        return value == null ? "" : value;
    }

    private static final class Invitation {
        final String address;
        final int port;
        final String code;

        Invitation(String address, int port, String code) {
            this.address = address;
            this.port = port;
            this.code = code;
        }
    }

    // MARK: - Self-Hosted Relay Node Manager

    private int dp(int value) {
        return ui.dp(value);
    }
}
