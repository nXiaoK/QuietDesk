package local.quietdesk.mobile.account;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.Intent;
import android.graphics.Bitmap;
import android.graphics.Color;
import android.net.Uri;
import android.os.Bundle;
import android.text.InputType;
import android.util.Base64;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowManager;
import android.widget.Button;
import android.widget.EditText;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.text.DateFormat;
import java.util.Date;
import java.util.Locale;
import local.quietdesk.mobile.MobileStrings;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.AppLanguage;
import local.quietdesk.mobile.ActionSheet;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.core.NativeBridge;
import local.quietdesk.mobile.host.HostCaptureService;
import local.quietdesk.mobile.qr.QrScannerActivity;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

public final class AccountActivity extends Activity {
    public static final String EXTRA_LOGIN_LINK = "local.quietdesk.mobile.account.login_link";
    public static final String EXTRA_DEVICES = "local.quietdesk.mobile.account.devices";
    private static final int SCAN = 28;
    private static final int TEXT = InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS;
    private AccountManager account;
    private MobileUi ui;
    private ScrollView scroll;
    private LinearLayout content;
    private TextView status;
    private EditText serverInput, usernameInput, passwordInput, totpInput;
    private String renderKey = "";
    private boolean changingTelemetry;
    private String draftUsername = "";
    private String draftPassword = "";
    private JSONObject snapshot = new JSONObject();
    private final AccountManager.Listener listener = this::showState;

    @Override protected void attachBaseContext(android.content.Context base) {
        super.attachBaseContext(AppLanguage.wrap(base));
    }

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        ui = new MobileUi(this);
        account = AccountManager.get(this);
        scroll = new ScrollView(this);
        scroll.setFillViewport(true);
        scroll.setBackgroundColor(ui.page);
        ui.applySystemInsets(scroll, ui.page, ui.page);
        setContentView(scroll);
        account.ensureStarted();
        String link = getIntent().getStringExtra(EXTRA_LOGIN_LINK);
        if (link != null) {
            getIntent().removeExtra(EXTRA_LOGIN_LINK);
            scroll.post(() -> confirmLink(link));
        }
    }

    @Override protected void onStart() {
        super.onStart();
        account.addListener(listener);
    }

    @Override protected void onStop() {
        account.removeListener(listener);
        super.onStop();
    }

    @Override protected void onDestroy() {
        if (passwordInput != null) passwordInput.setText("");
        if (totpInput != null) totpInput.setText("");
        draftPassword = "";
        super.onDestroy();
    }

    private void showState(JSONObject state, String failure) {
        snapshot = state;
        JSONObject login = object(state, "login");
        JSONObject server = object(state, "server");
        JSONObject error = object(login, "error");
        String phase = state.optString("phase");
        String key = phase + "|" + login.optString("stage") + "|" + login.optString("userCode") + "|" +
                error.optString("code") + "|" + login.optString("message") + "|" + login.optString("webURL") + "|" + server.optString("url") + "|" +
                mailUnavailable(server) + "|" + failure.isEmpty();
        if (phase.equals("loggedIn") || phase.equals("suspended")) {
            key += "|" + state.optJSONArray("devices") + "|" + state.optJSONArray("notices") + "|" +
                    state.optJSONObject("account") + "|" + supportsTemporaryAssistance(server) + "|" +
                    (SessionNotesScope.from(state) != null) + "|" + state.optLong("directoryEpoch", -1);
            for (var kind : TelemetryPreference.Kind.values()) {
                TelemetryPreference preference = TelemetryPreference.from(state, kind);
                key += "|" + (preference == null ? "absent" : preference.enabled());
            }
        }
        if (!key.equals(renderKey)) {
            renderKey = key;
            render(phase, login, server, failure);
        }
        if (status != null) {
            String message = !failure.isEmpty() ? failure : error.optString("message");
            if (message.isEmpty() && phase.equals("loggedOut")) {
                JSONArray notices = state.optJSONArray("notices");
                if (notices != null) for (int i = notices.length() - 1; i >= 0; i--) {
                    JSONObject notice = notices.optJSONObject(i);
                    if (notice != null && "signedOut".equals(notice.optString("type"))) {
                        message = getString(R.string.acct_signed_out);
                        break;
                    }
                }
            }
            if (message.isEmpty() && phase.equals("suspended")) message = getString(R.string.profile_suspended);
            if (message.isEmpty() && phase.equals("loggedIn") && !server.optBoolean("reachable"))
                message = getString(R.string.acct_offline);
            status.setText(message);
            status.setVisibility(message.isEmpty() ? View.GONE : View.VISIBLE);
        }
    }

    private void render(String phase, JSONObject login, JSONObject server, String failure) {
        String pendingUser = usernameInput == null ? draftUsername : textOf(usernameInput);
        String pendingPassword = textOf(passwordInput);
        String pendingServer = textOf(serverInput);
        usernameInput = passwordInput = totpInput = serverInput = null;
        int oldScroll = scroll.getScrollY();
        scroll.removeAllViews();
        content = ui.vertical();
        int pad = ui.dp(20);
        content.setPadding(pad, ui.dp(14), pad, ui.dp(28));
        int width = getResources().getConfiguration().screenWidthDp > 640 ? ui.dp(640) : ViewGroup.LayoutParams.MATCH_PARENT;
        scroll.addView(content, new ScrollView.LayoutParams(width, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER_HORIZONTAL));
        LinearLayout heading = ui.horizontal();
        ImageView back = ui.iconButton(MobileUi.Icon.BACK, getString(R.string.acct_back));
        back.setOnClickListener(v -> finish());
        heading.addView(back, new LinearLayout.LayoutParams(ui.dp(48), ui.dp(48)));
        boolean devices = phase.equals("loggedIn") && getIntent().getBooleanExtra(EXTRA_DEVICES, false);
        heading.addView(ui.text(getString(devices ? R.string.profile_devices : R.string.settings_account), 25, ui.text, true));
        add(heading, 0);
        status = ui.text("", 14, ui.danger, false);
        status.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        add(status, 8);

        if (!failure.isEmpty() && phase.isEmpty()) {
            button(getString(R.string.acct_retry), true, account::ensureStarted);
        } else if (phase.equals("loggedIn") || phase.equals("suspended")) {
            draftPassword = "";
            if (devices) renderDevices();
            else renderSignedIn(phase.equals("suspended"));
        } else if (phase.isEmpty()) {
            add(ui.text(getString(R.string.acct_launch), 14, ui.muted, false), 12);
        } else if (phase.equals("loggingIn")) {
            if ("deviceCode".equals(login.optString("stage"))) {
                title(getString(R.string.acct_code_login));
                add(ui.text(login.optString("userCode"), 30, ui.brand, true), 10);
                add(ui.text(getString(R.string.acct_verify, date(login.optLong("expiresAt"))), 14, ui.muted, false), 10);
            } else {
                String pending = login.optString("message", getString(R.string.profile_signing));
                add(ui.text(pending, 15, ui.text, true), 12);
                long expiry = login.optLong("expiresAt");
                if (expiry > 0) add(ui.text(getString(R.string.acct_expiry, date(expiry)), 14, ui.muted, false), 10);
            }
            button(getString(android.R.string.cancel), false, () -> act("account.login.cancel", new JSONObject()));
        } else {
            renderLogin(server, login, pendingServer, pendingUser, pendingPassword);
        }
        if (oldScroll > 0) scroll.post(() -> scroll.scrollTo(0, oldScroll));
    }

    private void renderLogin(JSONObject server, JSONObject login, String enteredServer, String user, String password) {
        add(ui.text(getString(R.string.acct_intro), 14, ui.muted, false), 12);
        button(getString(R.string.acct_scan), true, () -> startActivityForResult(new Intent(this, QrScannerActivity.class)
                .putExtra(QrScannerActivity.EXTRA_LOGIN_ONLY, true), SCAN));
        button(getString(R.string.acct_paste), false, () -> textDialog(getString(R.string.acct_paste), getString(R.string.acct_link), "", this::confirmLink));
        title(getString(R.string.acct_server));
        String saved = server.optString("url");
        serverInput = ui.input("https://", saved.isEmpty() ? enteredServer : saved, TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        add(serverInput, 6);
        button(getString(R.string.acct_connect), false, () -> probe(textOf(serverInput).trim(), ""));
        if (!saved.isEmpty()) button(getString(R.string.acct_clear), false, () -> {
            serverInput.setText("");
            act("account.server.clear", new JSONObject());
        });

        String setup = login.optString("webURL");
        if (!setup.isEmpty()) button(getString(R.string.acct_totp_setup), false, () -> openAccountPage(setup));
        title(getString(R.string.acct_credentials));
        usernameInput = ui.input(getString(R.string.acct_username), user, TEXT);
        String error = object(login, "error").optString("code");
        boolean needsTotp = error.equals("totp_required") || error.equals("totp_invalid");
        passwordInput = ui.input(getString(R.string.acct_password), needsTotp && password.isEmpty() ? draftPassword : password,
                InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
        draftPassword = "";
        passwordInput.setSaveEnabled(false);
        add(usernameInput, 6);
        add(passwordInput, 8);
        if (needsTotp) {
            totpInput = ui.input(getString(R.string.acct_otp), "", TEXT);
            totpInput.setSaveEnabled(false);
            add(totpInput, 8);
        }
        button(getString(R.string.hub_login), true, () -> {
            draftUsername = textOf(usernameInput).trim();
            draftPassword = textOf(passwordInput);
            JSONObject params = data("username", draftUsername, "password", draftPassword);
            if (totpInput != null) put(params, "totp", textOf(totpInput).trim());
            if (!textOf(usernameInput).isEmpty() && !textOf(passwordInput).isEmpty()) act("account.login.password", params);
            else message(getString(R.string.acct_missing));
        });
        button(getString(R.string.acct_code_signin), false, () -> act("account.login.deviceCode", new JSONObject()));
        if (mailUnavailable(server)) {
            add(ui.text(getString(R.string.acct_mail), 14, ui.muted, false), 8);
        }
    }

    private static boolean mailUnavailable(JSONObject server) {
        return server.optBoolean("reachable") &&
                Boolean.FALSE.equals(object(server, "features").opt("mailConfigured"));
    }

    private static boolean supportsTemporaryAssistance(JSONObject server) {
        return object(server, "features").optBoolean("temporaryAssist");
    }

    private void renderSignedIn(boolean suspended) {
        JSONObject owner = object(snapshot, "account");
        title(owner.optString("displayName", getString(R.string.hub_signed_in)));
        add(ui.text(owner.optString("username"), 14, ui.muted, false), 6);
        if (!suspended) {
            if (supportsTemporaryAssistance(object(snapshot, "server"))) {
                button(getString(R.string.workspace_assist), false, () -> startActivity(new Intent(this,
                        local.quietdesk.mobile.session.AssistanceActivity.class)));
            }
            if (SessionNotesScope.from(snapshot) != null) {
                button(getString(R.string.profile_notes), false, () -> startActivity(new Intent(this, SessionNotesActivity.class)));
            }
            button(getString(R.string.profile_devices), true, () -> startActivity(new Intent(this, AccountActivity.class)
                    .putExtra(EXTRA_DEVICES, true)));
            button(getString(R.string.acct_web), false, this::openWebManagement);
            for (var kind : TelemetryPreference.Kind.values()) {
                renderTelemetry(TelemetryPreference.from(snapshot, kind));
            }
            JSONArray notices = snapshot.optJSONArray("notices");
            if (notices != null) {
                for (int i = 0; i < notices.length(); i++) {
                    JSONObject notice = notices.optJSONObject(i);
                    if (notice == null || !"deviceApproval".equals(notice.optString("type"))) continue;
                    add(ui.text(notice.optString("text"), 14, ui.text, false), 8);
                    button(getString(R.string.acct_web), false, this::openWebManagement);
                    button(getString(R.string.acct_dismiss), false, () -> act("account.notices.dismiss", data("id", notice.optString("id"))));
                }
            }
        }
        button(getString(R.string.acct_logout), false, () -> ui.alert().setTitle(getString(R.string.acct_logout))
                .setMessage(getString(R.string.acct_logout_hint))
                .setNegativeButton(getString(android.R.string.cancel), null).setPositiveButton(getString(R.string.acct_logout), (d, w) -> act("account.logout", new JSONObject())).show());
    }

    private void renderDevices() {
        button(getString(R.string.acct_new), true, this::showEnrollmentQr);
        button(getString(R.string.acct_accept_code), false, () -> textDialog(getString(R.string.acct_approve), getString(R.string.acct_code), "", this::lookupCode));
        title(getString(R.string.profile_devices));
        JSONArray devices = snapshot.optJSONArray("devices");
        if (devices != null) for (int i = 0; i < devices.length(); i++) {
            JSONObject device = devices.optJSONObject(i);
            if (device == null) continue;
            String uuid = device.optString("uuid");
            String name = device.optString("name");
            Button row = button(name + " · " + formatDeviceId(device.optInt("nid"))
                    + (device.optBoolean("windowsUnattended") ? " · " + getString(R.string.acct_unattended) : "")
                    + (device.optBoolean("self") ? " · " + getString(R.string.profile_current) : ""), false, () -> showDevice(device, uuid, name));
            row.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
        }
    }

    private void renderTelemetry(TelemetryPreference preference) {
        if (preference == null) return;
        String name = getString(preference.kind() == TelemetryPreference.Kind.CONNECTIONS ? R.string.acct_reports : R.string.acct_incidents);
        boolean connections = preference.kind() == TelemetryPreference.Kind.CONNECTIONS;
        title(getString(R.string.acct_local, name));
        String description = getString(preference.enabled() ? R.string.acct_on : R.string.acct_off) + " · ";
        String summary = connections
                ? getString(R.string.acct_report_summary)
                : getString(R.string.acct_incident_summary);
        add(ui.text(description + preference.server() + "\n" + summary, 14, ui.muted, false), 6);
        button(getString(preference.enabled() ? R.string.acct_disable : R.string.acct_enable, name), false, () -> {
            if (changingTelemetry) return;
            if (preference.enabled()) { changeTelemetry(preference); return; }
            if (HostCaptureService.isRemoteControlAllowed()) {
                message(getString(R.string.acct_no_remote, name));
                return;
            }
            String details = connections
                    ? getString(R.string.acct_report_details)
                    : getString(R.string.acct_incident_details);
            ui.alert().setTitle(getString(R.string.acct_send, name))
                    .setMessage(getString(R.string.acct_destination, preference.server()) + "\n" + details)
                    .setNegativeButton(getString(android.R.string.cancel), null)
                    .setPositiveButton(getString(R.string.acct_allow_reports), (d, w) -> changeTelemetry(preference)).show();
        });
    }

    private void changeTelemetry(TelemetryPreference reviewed) {
        if (changingTelemetry || isFinishing() || isDestroyed()) return;
        if (!reviewed.canChange(TelemetryPreference.from(account.state(), reviewed.kind()), HostCaptureService.isRemoteControlAllowed())) {
            message(getString(R.string.acct_changed));
            return;
        }
        changingTelemetry = true;
        account.call(reviewed.kind().operation, reviewed.change(), (result, error) -> {
            changingTelemetry = false;
            if (!error.isEmpty() || result == null || !reviewed.acknowledged(result.optString("revision"))) {
                message(getString(R.string.acct_failed));
            }
        });
    }

    private void openWebManagement() {
        LoginScope login = LoginScope.from(snapshot);
        if (login == null) return;
        account.call("account.webLink", data("scope", login.scope()), (result, error) -> {
            if (isDestroyed() || isFinishing() || !login.equals(LoginScope.from(account.state()))) return;
            if (!error.isEmpty()) { message(error); return; }
            String link = result.optString("url");
            if (!LoginScope.validLink(account.state(), link, "")) { message(getString(R.string.hub_no_web)); return; }
            openAccountPage(link);
        });
    }

    private void openAccountPage(String address) {
        Uri url = Uri.parse(address);
        String host = url.getHost();
        boolean loopback = "127.0.0.1".equals(host) || "::1".equals(host) || "[::1]".equals(host);
        if (host == null || url.getUserInfo() != null || !("https".equals(url.getScheme()) ||
                loopback && "http".equals(url.getScheme()))) {
            message(getString(R.string.acct_web_error));
            return;
        }
        try { startActivity(new Intent(Intent.ACTION_VIEW, url)); }
        catch (RuntimeException unavailable) { message(getString(R.string.acct_web_error)); }
    }

    private void showDevice(JSONObject device, String uuid, String name) {
        boolean self = device.optBoolean("self");
        LoginScope login = LoginScope.from(snapshot);
        if (login == null) return;
        ActionSheet sheet = new ActionSheet(this, name, formatDeviceId(device.optInt("nid")));
        sheet.item(MobileUi.Icon.EDIT, getString(R.string.acct_rename), true, () -> textDialog(getString(R.string.acct_rename_device), getString(R.string.acct_name), name, value -> {
            if (value.trim().isEmpty()) { message(getString(R.string.profile_check_name)); return; }
            if (!stillPresent(login, uuid, name, self)) { message(getString(R.string.profile_stale)); return; }
            act("account.devices.rename", data("uuid", uuid, "name", value.trim()));
        }));
        if (!self) sheet.item(MobileUi.Icon.TRASH, getString(R.string.acct_remove_account), true, true, () ->
                ui.alert().setTitle(getString(R.string.acct_remove_device)).setMessage(getString(R.string.profile_remove_prompt, name))
                        .setNegativeButton(getString(android.R.string.cancel), null).setPositiveButton(getString(R.string.acct_remove), (d, w) -> {
                            if (!stillPresent(login, uuid, name, false)) { message(getString(R.string.profile_stale)); return; }
                            act("account.devices.remove", data("uuid", uuid));
                        }).show());
        sheet.show();
    }

    private boolean stillPresent(LoginScope owner, String uuid, String name, boolean self) {
        JSONObject current = account.state();
        if (!owner.equals(LoginScope.from(current))) return false;
        JSONArray devices = current.optJSONArray("devices");
        for (int i = 0; devices != null && i < devices.length(); i++) {
            JSONObject row = devices.optJSONObject(i);
            if (row != null && uuid.equals(row.optString("uuid")) && name.equals(row.optString("name"))
                    && row.optBoolean("self") == self) return true;
        }
        return false;
    }

    private void probe(String origin, String fingerprint) {
        if (origin.isEmpty()) { message(getString(R.string.acct_enter_server)); return; }
        JSONObject params = data("url", origin);
        if (!fingerprint.isEmpty()) put(params, "fingerprint", fingerprint);
        account.call("account.server.set", params, (result, error) -> {
            if (!error.isEmpty()) { message(error); return; }
            if (result.optBoolean("needsPin")) {
                String pin = result.optString("fingerprint");
                ui.alert().setTitle(getString(R.string.acct_review_pin))
                        .setMessage(getString(R.string.acct_trust_hint) + "\n\n" + pin)
                        .setNegativeButton(getString(android.R.string.cancel), null).setPositiveButton(getString(R.string.acct_trust), (d, w) -> probe(origin, pin)).show();
            }
        });
    }

    private void lookupCode(String code) {
        String entered = code.trim();
        account.call("account.enroll.lookup", data("userCode", entered), (result, error) -> {
            if (!error.isEmpty()) { message(error); return; }
            JSONObject device = object(result, "device");
            String description = device.optString("name") + " · " + device.optString("platform") +
                    "\n" + device.optString("model") + "  " + device.optString("ip");
            ui.alert().setTitle(getString(R.string.acct_allow_login)).setMessage(description).setNegativeButton(getString(R.string.acct_deny), (d, w) ->
                    act("account.enroll.approve", data("userCode", entered, "approve", false)))
                    .setNeutralButton(getString(android.R.string.cancel), null).setPositiveButton(getString(R.string.acct_allow), (d, w) ->
                            act("account.enroll.approve", data("userCode", entered, "approve", true))).show();
        });
    }

    private void showEnrollmentQr() {
        account.call("account.enroll.createLink", new JSONObject(), (result, error) -> {
            if (!error.isEmpty()) { message(error); return; }
            try {
                JSONObject qr = new JSONObject(NativeBridge.encodeQr(result.getString("link")));
                int size = qr.getInt("size");
                JSONArray rows = qr.getJSONArray("rows");
                if (!qr.optBoolean("ok") || size <= 0 || size > 177 || rows.length() != size) throw new IllegalStateException();
                int width = size + 8;
                int[] colors = new int[width * width];
                java.util.Arrays.fill(colors, Color.WHITE);
                for (int y = 0; y < size; y++) {
                    String row = rows.getString(y);
                    if (row.length() != size) throw new IllegalStateException();
                    for (int x = 0; x < size; x++)
                        if (row.charAt(x) == '1') colors[(y + 4) * width + x + 4] = Color.BLACK;
                }
                ImageView image = new ImageView(this);
                Bitmap bitmap = Bitmap.createBitmap(colors, width, width, Bitmap.Config.ARGB_8888);
                image.setImageBitmap(Bitmap.createScaledBitmap(bitmap, width * 6, width * 6, false));
                image.setContentDescription(getString(R.string.acct_qr_description));
                image.setAdjustViewBounds(true);
                AlertDialog dialog = ui.alert().setTitle(getString(R.string.acct_qr_title))
                        .setMessage(getString(R.string.acct_expiry, date(result.optLong("expiresAt")))).setView(image).setPositiveButton(getString(R.string.acct_close), null).create();
                if (dialog.getWindow() != null) dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
                dialog.show();
            } catch (Exception ignored) { message(getString(R.string.acct_qr_error)); }
        });
    }

    public static String loginLinkOrigin(String input) {
        if (input == null || !input.startsWith("quietdesk://enroll?") || input.length() > 512) return "";
        try {
            Uri uri = Uri.parse(input);
            if (uri.getFragment() != null || uri.getQueryParameters("s").size() != 1 ||
                    uri.getQueryParameters("t").size() != 1 || uri.getQueryParameters("f").size() > 1) return "";
            for (String key : uri.getQueryParameterNames())
                if (!key.equals("s") && !key.equals("t") && !key.equals("f")) return "";
            String token = uri.getQueryParameter("t");
            String encoded = uri.getQueryParameter("s");
            String pin = uri.getQueryParameter("f");
            if (encoded == null || !encoded.matches("[A-Za-z0-9_-]+") ||
                    token == null || !token.matches("[A-Za-z0-9_-]{43}") ||
                    pin != null && !pin.matches("[0-9a-f]{64}")) return "";
            String origin = new String(Base64.decode(encoded, Base64.URL_SAFE | Base64.NO_WRAP | Base64.NO_PADDING), StandardCharsets.UTF_8);
            URI server = new URI(origin);
            if (!"https".equals(server.getScheme()) || server.getHost() == null || server.getRawUserInfo() != null ||
                    server.getRawQuery() != null || server.getRawFragment() != null ||
                    (server.getRawPath() != null && !server.getRawPath().isEmpty()) || server.getPort() == 0) return "";
            return origin;
        } catch (Exception error) { return ""; }
    }

    private void confirmLink(String input) {
        String link = input.trim();
        String origin = loginLinkOrigin(link);
        if (origin.isEmpty()) { message(getString(R.string.acct_invalid_link)); return; }
        String pin = Uri.parse(link).getQueryParameter("f");
        String detail = getString(R.string.acct_confirm_origin) + "\n\n" + origin;
        if (pin != null) detail += "\n\n" + getString(R.string.acct_verify_pin) + "\n" + pin;
        ui.alert().setTitle(getString(R.string.acct_confirm_link)).setMessage(detail)
                .setNegativeButton(getString(android.R.string.cancel), null).setPositiveButton(getString(R.string.hub_login), (d, w) ->
                        act("account.login.link", data("link", link))).show();
    }

    @Override protected void onActivityResult(int request, int result, Intent data) {
        super.onActivityResult(request, result, data);
        if (request != SCAN) return;
        if (result == RESULT_OK && data != null) {
            String link = data.getStringExtra(QrScannerActivity.EXTRA_ACCOUNT_LINK);
            if (link != null) confirmLink(link);
        } else if (result == QrScannerActivity.RESULT_MANUAL_ENTRY) {
            textDialog(getString(R.string.acct_paste), getString(R.string.acct_link), "", this::confirmLink);
        }
    }

    public static String formatDeviceId(int nid) {
        return nid >= 100000000 && nid <= 999999999
                ? String.format(Locale.ROOT, "%03d %03d %03d", nid / 1000000, nid / 1000 % 1000, nid % 1000) : "";
    }

    public static String deviceStatus(JSONObject device) {
        return switch (device.optString("status")) {
            case "connectable" -> MobileStrings.get(R.string.devices_online);
            case "notSharing" -> MobileStrings.get(R.string.devices_not_sharing);
            case "needsUpgrade" -> MobileStrings.get(R.string.devices_upgrade);
            case "viewerOnly" -> MobileStrings.get(R.string.devices_viewer);
            case "offline" -> device.optLong("lastSeen") > 0
                    ? MobileStrings.get(R.string.acct_last_online, date(device.optLong("lastSeen")))
                    : MobileStrings.get(R.string.devices_offline);
            default -> MobileStrings.get(R.string.devices_unknown);
        };
    }

    private static String date(long seconds) {
        return DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.SHORT).format(new Date(seconds * 1000));
    }

    private void act(String operation, JSONObject params) {
        account.call(operation, params, (result, error) -> { if (!error.isEmpty()) message(error); });
    }

    private void textDialog(String title, String hint, String initial, java.util.function.Consumer<String> action) {
        EditText input = ui.input(hint, initial, TEXT);
        input.setSaveEnabled(false);
        LinearLayout holder = ui.vertical();
        int pad = ui.dp(18);
        holder.setPadding(pad, pad, pad, 0);
        holder.addView(input);
        AlertDialog dialog = ui.alert().setTitle(title).setView(holder).setNegativeButton(getString(android.R.string.cancel), null)
                .setPositiveButton(getString(R.string.acct_next), (d, w) -> action.accept(textOf(input))).create();
        if (dialog.getWindow() != null) dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        dialog.show();
    }

    private void message(String value) {
        if (!isFinishing() && status != null) {
            status.setText(value);
            status.setVisibility(View.VISIBLE);
            scroll.smoothScrollTo(0, 0);
        }
    }

    private void title(String label) { add(ui.text(label, 17, ui.text, true), 18); }

    private Button button(String label, boolean primary, Runnable action) {
        Button button = ui.button(label, primary);
        button.setOnClickListener(v -> action.run());
        add(button, 8);
        return button;
    }

    private void add(View view, int gap) {
        LinearLayout.LayoutParams layout = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        layout.topMargin = ui.dp(gap);
        content.addView(view, layout);
    }

    private static String textOf(EditText field) { return field == null ? "" : field.getText().toString(); }
    static JSONObject object(JSONObject value, String name) {
        JSONObject object = value.optJSONObject(name);
        return object == null ? new JSONObject() : object;
    }
    static JSONObject data(Object... entries) {
        JSONObject object = new JSONObject();
        for (int i = 0; i < entries.length; i += 2) put(object, (String) entries[i], entries[i + 1]);
        return object;
    }
    private static void put(JSONObject value, String key, Object item) {
        try { value.put(key, item); }
        catch (JSONException error) { throw new IllegalArgumentException(key, error); }
    }
}
