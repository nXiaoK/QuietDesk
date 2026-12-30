package local.quietdesk.mobile.storage;

import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.R;
import android.view.View;
import android.view.WindowManager;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.RadioButton;
import android.widget.RadioGroup;
import android.widget.ScrollView;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.Context;
import android.text.InputType;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.widget.Toast;
import local.quietdesk.mobile.core.NativeBridge;
import org.json.JSONObject;

public final class OutboundProxySettings {
    private static final String[] SCOPES = {"account", "relay", "direct"};
    private static final int[] LABELS = {R.string.proxy_account, R.string.proxy_relay, R.string.proxy_direct};

    private OutboundProxySettings() {}

    public static void install(Context context) {
        SecureCredentialStore store = new SecureCredentialStore(context);
        JSONObject scopes = new JSONObject();
        for (String scope : SCOPES) {
            if (!store.hasOutboundProxy(scope)) continue;
            Object value = JSONObject.NULL;
            try {
                value = new JSONObject(store.loadOutboundProxy(scope));
            } catch (Exception ignored) {
                // Keep the scope enabled so native dialing reports a configuration error.
            }
            try {
                scopes.put(scope, value);
            } catch (org.json.JSONException impossible) {
                throw new IllegalStateException(impossible);
            }
        }
        NativeBridge.configureOutboundProxy(scopes.toString());
    }

    public static void show(Activity activity) { new Editor(activity).show(); }

    /** All three scopes share one window. Radio changes are drafts until Save. */
    static final class Editor {
        private final Activity owner;
        private final MobileUi ui;
        private final SecureCredentialStore store;
        private final ScrollView scroll;
        private final LinearLayout body;
        final AlertDialog dialog;
        private int index = -1;
        private JSONObject saved;
        private EditText host, port, username, password;
        private CheckBox clear;
        private String protocol;
        private TextView error;

        Editor(Activity owner) {
            this.owner = owner;
            ui = new MobileUi(owner);
            store = new SecureCredentialStore(owner);
            scroll = new ScrollView(owner);
            body = ui.vertical();
            body.setPadding(ui.dp(20), ui.dp(10), ui.dp(20), ui.dp(12));
            scroll.addView(body);
            dialog = ui.alert().setView(scroll).setTitle(R.string.settings_proxy)
                    .setPositiveButton(R.string.hub_save, null).setNegativeButton(android.R.string.cancel, null).create();
            dialog.setOnDismissListener(ignored -> reset());
            dialog.setOnShowListener(ignored -> {
                dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> save());
                dialog.getButton(AlertDialog.BUTTON_NEGATIVE).setOnClickListener(v -> {
                    if (index < 0) dialog.dismiss();
                    else overview();
                });
                overview();
            });
            if (dialog.getWindow() != null) dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        }

        void show() { dialog.show(); }
        private String text(int label) { return owner.getString(label); }

        private void reset() {
            if (username != null) username.setText("");
            if (password != null) password.setText("");
            saved = null;
            host = port = username = password = null;
            body.removeAllViews();
            scroll.scrollTo(0, 0);
        }

        private void overview() {
            reset();
            index = -1;
            dialog.setTitle(R.string.settings_proxy);
            dialog.getButton(AlertDialog.BUTTON_POSITIVE).setVisibility(View.GONE);
            dialog.getButton(AlertDialog.BUTTON_NEGATIVE).setText(R.string.relay_close);
            body.addView(ui.text(text(R.string.proxy_scope), 14, ui.muted, false));
            for (int i = 0; i < SCOPES.length; ++i) {
                int scope = i;
                boolean required = store.hasOutboundProxy(SCOPES[scope]);
                String value = text(required ? R.string.proxy_required : R.string.proxy_default);
                Button button = ui.button(text(LABELS[i]) + " · " + value, false);
                button.setOnClickListener(v -> edit(scope));
                add(body, button);
            }
        }

        private void edit(int scope) {
            reset();
            index = scope;
            dialog.setTitle(LABELS[scope]);
            dialog.getButton(AlertDialog.BUTTON_POSITIVE).setVisibility(View.VISIBLE);
            dialog.getButton(AlertDialog.BUTTON_NEGATIVE).setText(R.string.proxy_cancel);
            boolean existing = store.hasOutboundProxy(SCOPES[scope]);
            if (existing) {
                try {
                    String raw = store.loadOutboundProxy(SCOPES[scope]);
                    if (raw != null && NativeBridge.validateOutboundProxy(raw)) saved = new JSONObject(raw);
                } catch (Exception ignored) { }
            }
            protocol = saved != null ? saved.optString("protocol") : existing ? null : "";
            if (existing && saved == null) body.addView(ui.text(text(R.string.proxy_unreadable), 14, ui.danger, false));
            body.addView(ui.text(text(R.string.proxy_protocol), 15, ui.text, true));
            RadioGroup options = new RadioGroup(owner);
            body.addView(options);
            LinearLayout form = ui.vertical();
            body.addView(form);
            form.setVisibility(protocol == null || protocol.isEmpty() ? View.GONE : View.VISIBLE);
            for (String value : new String[]{"", "connect", "socks5"}) {
                RadioButton option = new RadioButton(owner);
                option.setId(View.generateViewId());
                option.setText(value.isEmpty() ? text(R.string.proxy_default) : value.equals("connect") ? "HTTP CONNECT" : "SOCKS5");
                option.setTextColor(ui.text);
                option.setMinHeight(ui.dp(44));
                options.addView(option);
                if (value.equals(protocol)) options.check(option.getId());
                option.setOnClickListener(v -> {
                    protocol = value;
                    form.setVisibility(value.isEmpty() ? View.GONE : View.VISIBLE);
                    error.setVisibility(View.GONE);
                });
            }
            add(form, ui.text(text(R.string.proxy_hint), 13, ui.muted, false));
            host = field(form, R.string.proxy_address, saved == null ? "" : saved.optString("host"), InputType.TYPE_CLASS_TEXT);
            port = field(form, R.string.proxy_port, saved == null ? "" : saved.optString("port"), InputType.TYPE_CLASS_NUMBER);
            int secret = InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD;
            username = field(form, R.string.proxy_user, "", secret);
            password = field(form, R.string.proxy_password, "", secret);
            clear = new CheckBox(owner);
            if (hasAuthentication()) {
                add(form, ui.text(text(R.string.proxy_keep), 13, ui.muted, false));
                clear.setText(R.string.proxy_clear);
                clear.setTextColor(ui.text);
                clear.setOnCheckedChangeListener((check, yes) -> {
                    username.setEnabled(!yes);
                    password.setEnabled(!yes);
                });
                add(form, clear);
            }
            error = ui.text("", 14, ui.danger, false);
            error.setVisibility(View.GONE);
            error.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
            add(body, error);
        }

        private void add(LinearLayout parent, View view) {
            var params = new LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
            params.topMargin = ui.dp(9);
            parent.addView(view, params);
        }

        private EditText field(LinearLayout form, int name, String initial, int type) {
            EditText input = ui.input(text(name), initial, type | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
            input.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
            input.setSaveEnabled(false);
            add(form, input);
            return input;
        }

        private boolean hasAuthentication() { return saved != null && !saved.optString("username").isEmpty(); }

        private void fail(int message) {
            error.setVisibility(View.VISIBLE);
            error.setText(message);
            scroll.post(() -> scroll.smoothScrollTo(0, body.getHeight()));
        }

        private void save() {
            if (index < 0) return;
            if (protocol == null) { fail(R.string.proxy_unreadable); return; }
            String profile = null;
            if (!protocol.isEmpty()) {
                try {
                    String address = host.getText().toString().trim();
                    int number = Integer.parseInt(port.getText().toString());
                    String user = clear.isChecked() ? "" : username.getText().toString();
                    String secret = clear.isChecked() ? "" : password.getText().toString();
                    if (user.isEmpty() && secret.isEmpty() && !clear.isChecked() && hasAuthentication()) {
                        if (!protocol.equals(saved.optString("protocol")) || number != saved.optInt("port") ||
                                !address.equalsIgnoreCase(saved.optString("host"))) {
                            fail(R.string.proxy_changed);
                            return;
                        }
                        user = saved.getString("username");
                        secret = saved.getString("password");
                    }
                    profile = new JSONObject().put("protocol", protocol).put("host", address).put("port", number)
                            .put("username", user).put("password", secret).toString();
                    if (!NativeBridge.validateOutboundProxy(profile)) { fail(R.string.proxy_bad); return; }
                } catch (org.json.JSONException | NumberFormatException invalid) { fail(R.string.proxy_bad); return; }
            }
            try {
                store.saveOutboundProxy(SCOPES[index], profile);
                dialog.dismiss();
                Toast.makeText(owner, R.string.proxy_saved, Toast.LENGTH_LONG).show();
            } catch (Exception failure) { fail(R.string.proxy_error); }
        }
    }
}
