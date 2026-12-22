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
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.core.NativeBridge;
import local.quietdesk.mobile.host.HostCaptureService;
import local.quietdesk.mobile.qr.QrScannerActivity;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

public final class AccountActivity extends Activity {
    public static final String EXTRA_LOGIN_LINK = "local.quietdesk.mobile.account.login_link";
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
                        message = "此设备已退出账号，需要重新登录。";
                        break;
                    }
                }
            }
            if (message.isEmpty() && phase.equals("suspended")) message = "账号已停用";
            if (message.isEmpty() && phase.equals("loggedIn") && !server.optBoolean("reachable"))
                message = "无法连接账号服务，已登录的设备仍可互连。";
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
        ImageView back = ui.iconButton(MobileUi.Icon.BACK, "返回");
        back.setOnClickListener(v -> finish());
        heading.addView(back, new LinearLayout.LayoutParams(ui.dp(48), ui.dp(48)));
        heading.addView(ui.text("账号", 25, ui.text, true));
        add(heading, 0);
        status = ui.text("", 14, ui.danger, false);
        status.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        add(status, 8);

        if (!failure.isEmpty() && phase.isEmpty()) {
            button("重试", true, account::ensureStarted);
        } else if (phase.equals("loggedIn") || phase.equals("suspended")) {
            draftPassword = "";
            renderSignedIn(phase.equals("suspended"));
        } else if (phase.isEmpty()) {
            add(ui.text("正在启动账号内核…", 14, ui.muted, false), 12);
        } else if (phase.equals("loggingIn")) {
            if ("deviceCode".equals(login.optString("stage"))) {
                title("设备码登录");
                add(ui.text(login.optString("userCode"), 30, ui.brand, true), 10);
                add(ui.text("在已登录设备的账号页确认设备码。有效至 " +
                        date(login.optLong("expiresAt")), 14, ui.muted, false), 10);
            } else {
                String pending = login.optString("message", "正在登录…");
                add(ui.text(pending, 15, ui.text, true), 12);
                long expiry = login.optLong("expiresAt");
                if (expiry > 0) add(ui.text("有效至 " + date(expiry), 14, ui.muted, false), 10);
            }
            button("取消", false, () -> act("account.login.cancel", new JSONObject()));
        } else {
            renderLogin(server, login, pendingServer, pendingUser, pendingPassword);
        }
        if (oldScroll > 0) scroll.post(() -> scroll.scrollTo(0, oldScroll));
    }

    private void renderLogin(JSONObject server, JSONObject login, String enteredServer, String user, String password) {
        add(ui.text("登录后可直接连接本账号中已开启共享的设备，无需配对码。", 14, ui.muted, false), 12);
        button("扫码登录", true, () -> startActivityForResult(new Intent(this, QrScannerActivity.class)
                .putExtra(QrScannerActivity.EXTRA_LOGIN_ONLY, true), SCAN));
        button("粘贴登录链接", false, () -> textDialog("粘贴登录链接", "登录链接", "", this::confirmLink));
        title("账号服务器");
        String saved = server.optString("url");
        serverInput = ui.input("https://", saved.isEmpty() ? enteredServer : saved, TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        add(serverInput, 6);
        button("连接服务器", false, () -> probe(textOf(serverInput).trim(), ""));
        if (!saved.isEmpty()) button("清除服务器", false, () -> {
            serverInput.setText("");
            act("account.server.clear", new JSONObject());
        });

        String setup = login.optString("webURL");
        if (!setup.isEmpty()) button("在网页开启两步验证", false, () -> openAccountPage(setup));
        title("账号密码登录");
        usernameInput = ui.input("用户名或邮箱", user, TEXT);
        String error = object(login, "error").optString("code");
        boolean needsTotp = error.equals("totp_required") || error.equals("totp_invalid");
        passwordInput = ui.input("密码", needsTotp && password.isEmpty() ? draftPassword : password,
                InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
        draftPassword = "";
        passwordInput.setSaveEnabled(false);
        add(usernameInput, 6);
        add(passwordInput, 8);
        if (needsTotp) {
            totpInput = ui.input("两步验证码或恢复码", "", TEXT);
            totpInput.setSaveEnabled(false);
            add(totpInput, 8);
        }
        button("登录", true, () -> {
            draftUsername = textOf(usernameInput).trim();
            draftPassword = textOf(passwordInput);
            JSONObject params = data("username", draftUsername, "password", draftPassword);
            if (totpInput != null) put(params, "totp", textOf(totpInput).trim());
            if (!textOf(usernameInput).isEmpty() && !textOf(passwordInput).isEmpty()) act("account.login.password", params);
            else message("请输入账号和密码");
        });
        button("使用设备码登录", false, () -> act("account.login.deviceCode", new JSONObject()));
        if (mailUnavailable(server)) {
            add(ui.text("邮件服务未配置，无法发送验证码或重置邮件。", 14, ui.muted, false), 8);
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
        title(owner.optString("displayName", "已登录账号"));
        add(ui.text(owner.optString("username"), 14, ui.muted, false), 6);
        if (!suspended) {
            if (supportsTemporaryAssistance(object(snapshot, "server"))) {
                button("临时协助", false, () -> startActivity(new Intent(this,
                        local.quietdesk.mobile.session.AssistanceActivity.class)));
            }
            if (SessionNotesScope.from(snapshot) != null) {
                button("会后留言", false, () -> startActivity(new Intent(this, SessionNotesActivity.class)));
            }
            button("添加其他设备", true, this::showEnrollmentQr);
            button("确认其他设备的设备码", false, () -> textDialog("确认另一台设备", "设备码", "", this::lookupCode));
            button("网页管理", false, this::openWebManagement);
            for (var kind : TelemetryPreference.Kind.values()) {
                renderTelemetry(TelemetryPreference.from(snapshot, kind));
            }
            JSONArray notices = snapshot.optJSONArray("notices");
            if (notices != null) {
                for (int i = 0; i < notices.length(); i++) {
                    JSONObject notice = notices.optJSONObject(i);
                    if (notice == null || !"deviceApproval".equals(notice.optString("type"))) continue;
                    add(ui.text(notice.optString("text"), 14, ui.text, false), 8);
                    button("网页管理", false, this::openWebManagement);
                    button("知道了", false, () -> act("account.notices.dismiss", data("id", notice.optString("id"))));
                }
            }
            title("设备管理");
            JSONArray devices = snapshot.optJSONArray("devices");
            if (devices != null) for (int i = 0; i < devices.length(); i++) {
                JSONObject device = devices.optJSONObject(i);
                if (device == null) continue;
                String uuid = device.optString("uuid");
                String name = device.optString("name");
                Button row = button(name + " · " + formatDeviceId(device.optInt("nid"))
                        + (device.optBoolean("windowsUnattended") ? " · 开机无人值守" : "")
                        + (device.optBoolean("self") ? "（本机）" : ""), false, () -> showDevice(device, uuid, name));
                row.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
            }
        }
        button("退出登录", false, () -> ui.alert().setTitle("退出登录")
                .setMessage("退出后，此设备将从账号中移除，账号线路停用。手动配对的连接和记录不受影响。")
                .setNegativeButton("取消", null).setPositiveButton("退出登录", (d, w) -> act("account.logout", new JSONObject())).show());
    }

    private void renderTelemetry(TelemetryPreference preference) {
        if (preference == null) return;
        String name = preference.kind().title;
        boolean connections = preference.kind() == TelemetryPreference.Kind.CONNECTIONS;
        title("本设备的" + name);
        String description = preference.enabled() ? "已开启 · " : "已关闭 · ";
        String summary = connections
                ? "逐次记录连接和传输切换。管理员可按账号和设备查看和导出，最多保留 14 天。"
                : "只发送故障分类、版本和平台信息。统计按天汇总，保留 14 天。";
        add(ui.text(description + preference.server() + "\n" + summary, 14, ui.muted, false), 6);
        button(preference.enabled() ? "关闭" + name : "开启" + name + "…", false, () -> {
            if (changingTelemetry) return;
            if (preference.enabled()) { changeTelemetry(preference); return; }
            if (HostCaptureService.isRemoteControlAllowed()) {
                message("请先关闭本机远程控制，再在本机开启" + name + "。");
                return;
            }
            String details = connections
                    ? "开启后自动发送新连接的时间、结果、平台、线路、质量指标和切换事件。管理员可按账号和设备查看和导出。不上传画面、输入、剪贴板、密码、连接地址或原始日志。关闭后停止上报并清空待发送记录。"
                    : "请求使用设备签名，服务器可识别来源。仅上报版本、平台、架构、角色、阶段及错误分类。Android 11 及以上还会在重启应用后检查上次崩溃或无响应的分类。不会发送画面、输入、剪贴板、连接地址、堆栈或原始日志。可随时关闭。";
            ui.alert().setTitle("允许发送本设备的" + name + "？")
                    .setMessage("接收服务器 " + preference.server() + "\n" + details)
                    .setNegativeButton("取消", null)
                    .setPositiveButton("允许发送", (d, w) -> changeTelemetry(preference)).show();
        });
    }

    private void changeTelemetry(TelemetryPreference reviewed) {
        if (changingTelemetry || isFinishing() || isDestroyed()) return;
        if (!reviewed.canChange(TelemetryPreference.from(account.state(), reviewed.kind()), HostCaptureService.isRemoteControlAllowed())) {
            message("账号或远程控制状态已变化，请重新确认。");
            return;
        }
        changingTelemetry = true;
        account.call(reviewed.kind().operation, reviewed.change(), (result, error) -> {
            changingTelemetry = false;
            if (!error.isEmpty() || result == null || !reviewed.acknowledged(result.optString("revision"))) {
                message("未能确认" + reviewed.kind().title + "设置，请刷新后重试。");
            }
        });
    }

    private void openWebManagement() {
        account.call("account.webLink", new JSONObject(), (result, error) -> {
            if (!error.isEmpty()) { message(error); return; }
            openAccountPage(result.optString("url"));
        });
    }

    private void openAccountPage(String address) {
        Uri url = Uri.parse(address);
        String host = url.getHost();
        boolean loopback = "127.0.0.1".equals(host) || "::1".equals(host) || "[::1]".equals(host);
        if (host == null || url.getUserInfo() != null || !("https".equals(url.getScheme()) ||
                loopback && "http".equals(url.getScheme()))) {
            message("无法打开账号网页");
            return;
        }
        try { startActivity(new Intent(Intent.ACTION_VIEW, url)); }
        catch (RuntimeException unavailable) { message("无法打开账号网页"); }
    }

    private void showDevice(JSONObject device, String uuid, String name) {
        boolean self = device.optBoolean("self");
        String[] actions = self ? new String[]{"重命名"} : new String[]{"重命名", "移出账号"};
        ui.alert().setTitle(name).setItems(actions, (dialog, which) -> {
            if (which == 0) textDialog("重命名设备", "设备名称", name, value ->
                    act("account.devices.rename", data("uuid", uuid, "name", value.trim())));
            else ui.alert().setTitle("移出设备").setMessage("将「" + name + "」从此账号中移除？")
                    .setNegativeButton("取消", null).setPositiveButton("移出", (d, w) ->
                            act("account.devices.remove", data("uuid", uuid))).show();
        }).show();
    }

    private void probe(String origin, String fingerprint) {
        if (origin.isEmpty()) { message("请输入账号服务器地址"); return; }
        JSONObject params = data("url", origin);
        if (!fingerprint.isEmpty()) put(params, "fingerprint", fingerprint);
        account.call("account.server.set", params, (result, error) -> {
            if (!error.isEmpty()) { message(error); return; }
            if (result.optBoolean("needsPin")) {
                String pin = result.optString("fingerprint");
                ui.alert().setTitle("核对服务器指纹")
                        .setMessage("此服务器使用自签证书。请向管理员核对指纹后再信任：\n\n" + pin)
                        .setNegativeButton("取消", null).setPositiveButton("信任", (d, w) -> probe(origin, pin)).show();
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
            ui.alert().setTitle("允许此设备登录？").setMessage(description).setNegativeButton("拒绝", (d, w) ->
                    act("account.enroll.approve", data("userCode", entered, "approve", false)))
                    .setNeutralButton("取消", null).setPositiveButton("允许", (d, w) ->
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
                image.setContentDescription("添加设备的账号登录二维码");
                image.setAdjustViewBounds(true);
                AlertDialog dialog = ui.alert().setTitle("在另一台设备扫码登录")
                        .setMessage("有效至 " + date(result.optLong("expiresAt"))).setView(image).setPositiveButton("关闭", null).create();
                if (dialog.getWindow() != null) dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
                dialog.show();
            } catch (Exception ignored) { message("无法生成登录二维码"); }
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
        if (origin.isEmpty()) { message("登录链接无效"); return; }
        String pin = Uri.parse(link).getQueryParameter("f");
        String detail = "使用来自以下服务器的登录链接？\n\n" + origin;
        if (pin != null) detail += "\n\n请核对证书指纹：\n" + pin;
        ui.alert().setTitle("确认扫码登录").setMessage(detail)
                .setNegativeButton("取消", null).setPositiveButton("登录", (d, w) ->
                        act("account.login.link", data("link", link))).show();
    }

    @Override protected void onActivityResult(int request, int result, Intent data) {
        super.onActivityResult(request, result, data);
        if (request != SCAN) return;
        if (result == RESULT_OK && data != null) {
            String link = data.getStringExtra(QrScannerActivity.EXTRA_ACCOUNT_LINK);
            if (link != null) confirmLink(link);
        } else if (result == QrScannerActivity.RESULT_MANUAL_ENTRY) {
            textDialog("粘贴登录链接", "登录链接", "", this::confirmLink);
        }
    }

    public static String formatDeviceId(int nid) {
        return nid >= 100000000 && nid <= 999999999
                ? String.format(Locale.ROOT, "%03d %03d %03d", nid / 1000000, nid / 1000 % 1000, nid % 1000) : "";
    }

    public static String deviceStatus(JSONObject device) {
        return switch (device.optString("status")) {
            case "connectable" -> "可连接";
            case "notSharing" -> "未开启共享";
            case "needsUpgrade" -> "对端需升级";
            case "viewerOnly" -> "仅主控设备";
            case "offline" -> device.optLong("lastSeen") > 0 ? "离线 · 最后在线 " + date(device.optLong("lastSeen")) : "离线";
            default -> "状态暂不可用";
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
        AlertDialog dialog = ui.alert().setTitle(title).setView(holder).setNegativeButton("取消", null)
                .setPositiveButton("继续", (d, w) -> action.accept(textOf(input))).create();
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
