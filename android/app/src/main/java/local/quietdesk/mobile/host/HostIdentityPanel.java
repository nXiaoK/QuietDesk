package local.quietdesk.mobile.host;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.graphics.Typeface;
import android.os.Build;
import android.os.PersistableBundle;
import android.text.InputType;
import android.view.View;
import android.widget.ArrayAdapter;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.Switch;
import android.widget.TextView;
import android.widget.Toast;
import java.util.List;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.account.AccountManager;
import local.quietdesk.mobile.account.LoginScope;
import local.quietdesk.mobile.storage.AccountHostTrustStore;
import org.json.JSONObject;

/** Account access, device ID and verification settings for the Share tab. */
final class HostIdentityPanel {
    private final HostSharingViews views;
    private final Activity activity;
    private final MobileUi ui;
    private final AccountManager account;
    private LinearLayout accountPanel;
    private LinearLayout idPanel;
    private TextView idNumber;
    private TextView idCode;
    private TextView idStatus;
    private Button idReveal;
    private Button idCopy;
    private boolean idCodeVisible;
    private Switch accountDirectSwitch;
    private Switch confirmAccountDirectSwitch;
    private boolean renderingAccountSettings;
    private boolean updatingAccountSettings;
    private LoginScope owner;
    private HostSharingViews.Details settings;
    private AlertDialog editor;
    private HostIDListsDialog idListsDialog;
    private String visibleIDPolicy = "";

    HostIdentityPanel(HostSharingViews views, AccountManager account) {
        this.views = views;
        activity = views.activity;
        ui = views.ui;
        this.account = account;
        owner = LoginScope.from(account.state());
    }

    void mount(LinearLayout content) {
        accountPanel = ui.vertical();
        views.addSectionTitle(accountPanel, activity.getString(R.string.workspace_account_direct));
        LinearLayout accountOptions = views.card(17, 12);
        accountOptions.setOrientation(LinearLayout.VERTICAL);
        accountDirectSwitch = accountSwitch(activity.getString(R.string.host_allow_account_direct), "accountDirect");
        confirmAccountDirectSwitch = accountSwitch(activity.getString(R.string.host_confirm_account_direct), "confirmAccountDirect");
        accountOptions.addView(accountDirectSwitch);
        accountOptions.addView(confirmAccountDirectSwitch);
        accountPanel.addView(accountOptions);
        content.addView(accountPanel, views.spaced(12));
        content.addView(buildIDPanel(), views.spaced(12));
        renderAccountSettings();
    }

    void accountChanged(JSONObject state) {
        LoginScope current = LoginScope.from(state);
        if (!java.util.Objects.equals(owner, current)) {
            close();
            owner = current;
        }
        renderAccountSettings();
        refreshIDPolicyDialog(state.optJSONObject("idConnect"));
        if (idListsDialog != null && !idListsDialog.currentMember()) {
            idListsDialog.close();
            idListsDialog = null;
        }
    }

    void close() {
        if (idCodeVisible) {
            idCodeVisible = false;
            renderIDPanel();
        }
        closeSettings();
        if (idListsDialog != null) idListsDialog.close();
        idListsDialog = null;
    }

    private void closeSettings() {
        if (editor != null) editor.dismiss();
        editor = null;
        if (settings != null) settings.dialog.dismiss();
        settings = null;
    }

    private boolean currentLogin() {
        return owner != null && owner.equals(LoginScope.from(account.state()))
                && !activity.isFinishing() && !activity.isDestroyed();
    }

    private Switch accountSwitch(String title, String setting) {
        Switch toggle = new Switch(activity);
        toggle.setText(title);
        toggle.setTextColor(ui.text);
        toggle.setMinHeight(ui.dp(48));
        toggle.setOnCheckedChangeListener((button, value) -> {
            if (renderingAccountSettings || updatingAccountSettings) return;
            try {
                LoginScope requestedBy = owner;
                updatingAccountSettings = true;
                accountDirectSwitch.setEnabled(false);
                confirmAccountDirectSwitch.setEnabled(false);
                account.call("account.settings.set", new JSONObject().put(setting, value), (result, error) -> {
                    updatingAccountSettings = false;
                    if (activity.isDestroyed()) return;
                    if (requestedBy == null || !requestedBy.equals(LoginScope.from(account.state()))) {
                        renderAccountSettings();
                        return;
                    }
                    renderAccountSettings(result == null ? account.state().optJSONObject("settings") : result);
                    if (!error.isEmpty()) {
                        Toast.makeText(activity, error, Toast.LENGTH_LONG).show();
                    }
                });
            } catch (org.json.JSONException impossible) {
                updatingAccountSettings = false;
                renderAccountSettings();
            }
        });
        return toggle;
    }

    private void renderAccountSettings() {
        renderAccountSettings(account.state().optJSONObject("settings"));
    }

    private void renderAccountSettings(JSONObject settings) {
        if (accountPanel == null) return;
        accountPanel.setVisibility(account.signedIn() ? View.VISIBLE : View.GONE);
        renderIDPanel();
        if (settings == null || updatingAccountSettings) return;
        boolean direct = settings.optBoolean("accountDirect");
        renderingAccountSettings = true;
        accountDirectSwitch.setChecked(direct);
        confirmAccountDirectSwitch.setChecked(settings.optBoolean("confirmAccountDirect"));
        accountDirectSwitch.setEnabled(true);
        confirmAccountDirectSwitch.setEnabled(direct);
        renderingAccountSettings = false;
    }

    private LinearLayout buildIDPanel() {
        idPanel = views.card(16, 12);
        idPanel.addView(ui.text(activity.getString(R.string.host_id_title), 17, ui.text, true));
        idNumber = ui.text("", 17, ui.text, true);
        idPanel.addView(idNumber, views.spaced(8));
        Button copyNumber = views.button(activity.getString(R.string.host_copy_id), false);
        copyNumber.setOnClickListener(view -> {
            JSONObject device = account.state().optJSONObject("device");
            if (device != null && device.optLong("nid") > 0) copyIDValue(activity.getString(R.string.roster_device), String.valueOf(device.optLong("nid")), false);
        });
        idPanel.addView(copyNumber, views.spaced(4));
        idCode = ui.text("", 18, ui.text, true);
        idCode.setTypeface(Typeface.MONOSPACE);
        idPanel.addView(idCode, views.spaced(8));
        idReveal = views.button(activity.getString(R.string.host_reveal_code), false);
        idReveal.setOnClickListener(view -> {
            idCodeVisible = !idCodeVisible;
            renderIDPanel();
        });
        idCopy = views.button(activity.getString(R.string.host_copy_code), false);
        idCopy.setOnClickListener(view -> {
            JSONObject state = account.state().optJSONObject("idConnect");
            if (state != null && !state.optString("code").isEmpty()) copyIDValue(activity.getString(R.string.host_code), state.optString("code"), true);
        });
        LinearLayout actions = ui.horizontal();
        actions.addView(idReveal, new LinearLayout.LayoutParams(0, -2, 1f));
        actions.addView(idCopy, new LinearLayout.LayoutParams(0, -2, 1f));
        idPanel.addView(actions, views.spaced(4));
        Button refresh = views.button(activity.getString(R.string.host_refresh_code), false);
        refresh.setOnClickListener(view -> account.call("idconnect.refreshCode", new JSONObject(), this::handleIDSetting));
        idPanel.addView(refresh, views.spaced(4));
        idStatus = ui.text("", 13, ui.muted, false);
        idPanel.addView(idStatus, views.spaced(6));
        Button settings = views.button(activity.getString(R.string.host_id_settings), false);
        settings.setOnClickListener(view -> showIDSettings());
        idPanel.addView(settings, views.spaced(5));
        return idPanel;
    }

    private void renderIDPanel() {
        if (idPanel == null) return;
        JSONObject state = account.state().optJSONObject("idConnect");
        JSONObject device = account.state().optJSONObject("device");
        if (state == null || device == null || !account.signedIn()) {
            idCodeVisible = false;
            idCode.setText("");
            idPanel.setVisibility(View.GONE);
            return;
        }
        idPanel.setVisibility(View.VISIBLE);
        long nid = device.optLong("nid");
        idNumber.setText(nid > 0 ? groupedID(nid) : activity.getString(R.string.host_id_unavailable));
        String code = state.optString("code");
        idCode.setText(code.isEmpty() ? activity.getString(R.string.host_code_preparing) : idCodeVisible ? code : "••••••");
        idReveal.setText(idCodeVisible ? activity.getString(R.string.host_hide_code) : activity.getString(R.string.host_reveal_code));
        idReveal.setEnabled(!code.isEmpty());
        idCopy.setEnabled(!code.isEmpty());
        long seconds = state.optLong("lockedUntil") - System.currentTimeMillis() / 1000;
        String info = seconds > 0 ? activity.getString(R.string.host_id_locked, (seconds + 59) / 60)
                : state.optBoolean("available") ? "" : state.optString("reason");
        idStatus.setText(info);
        idStatus.setVisibility(info.isEmpty() ? View.GONE : View.VISIBLE);
    }

    static String groupedID(long nid) {
        String id = String.format(java.util.Locale.ROOT, "%09d", nid);
        return id.substring(0, 3) + " " + id.substring(3, 6) + " " + id.substring(6);
    }

    private void copyIDValue(String label, String value, boolean sensitive) {
        ClipboardManager clipboard = activity.getSystemService(ClipboardManager.class);
        if (clipboard == null) return;
        ClipData clip = ClipData.newPlainText(label, value);
        if (sensitive && Build.VERSION.SDK_INT >= 24) {
            PersistableBundle extras = new PersistableBundle();
            extras.putBoolean("android.content.extra.IS_SENSITIVE", true);
            clip.getDescription().setExtras(extras);
        }
        clipboard.setPrimaryClip(clip);
        Toast.makeText(activity, activity.getString(R.string.host_id_copied, label), Toast.LENGTH_SHORT).show();
    }

    private void showIDSettings() {
        if (!currentLogin()) return;
        JSONObject state = account.state().optJSONObject("idConnect");
        if (state == null) return;
        LinearLayout content = views.dialogContent();
        addIDChoice(content, state, R.string.host_id_access, "permission",
                new int[]{R.string.host_id_access_code, R.string.host_id_access_confirm,
                        R.string.host_id_access_account, R.string.host_id_access_none},
                new String[]{"all", "confirm", "accountOnly", "none"});
        addIDChoice(content, state, R.string.host_verification, "verify",
                new int[]{R.string.host_verify_code, R.string.host_verify_password, R.string.host_verify_both},
                new String[]{"temp", "fixed", "both"});
        addIDChoice(content, state, R.string.host_code_format, "codeStyle",
                new int[]{R.string.host_code_digits, R.string.host_code_alnum_six, R.string.host_code_alnum_eight},
                new String[]{"digits6", "alnum6", "alnum8"});
        addIDChoice(content, state, R.string.host_code_rotation, "rotate",
                new int[]{R.string.host_rotate_manually, R.string.host_rotate_after_session, R.string.host_rotate_hourly,
                        R.string.host_rotate_twice_daily, R.string.host_rotate_daily},
                new String[]{"manual", "afterSession", "hourly", "12h", "daily"});
        int minimum = state.optInt("minFixedPassword", 8);
        boolean canEditPassword = state.optBoolean("allowsFixedPassword", true);
        String fixedReason = HostIDListsDialog.restriction(activity, state, "verify", "fixed");
        Button password = views.button(activity.getString(state.optBoolean("hasPassword")
                ? R.string.host_password_change : R.string.host_password_set), false);
        password.setEnabled(canEditPassword);
        password.setOnClickListener(view -> showFixedPassword(state.optBoolean("hasPassword"), minimum));
        content.addView(password, views.spaced(8));
        if (!canEditPassword) content.addView(ui.text(fixedReason.isEmpty() ? activity.getString(R.string.host_password_disabled) : fixedReason, 13, ui.muted, false), views.spaced(4));
        if (state.has("listMode")) {
            Button lists = views.button(activity.getString(R.string.roster_manage), false);
            lists.setOnClickListener(view -> {
                closeSettings();
                HostIDListsDialog listsPage = new HostIDListsDialog(activity, ui, account);
                idListsDialog = listsPage;
                listsPage.open(() -> {
                    if (idListsDialog != listsPage) return;
                    idListsDialog = null;
                    showIDSettings();
                });
            });
            content.addView(lists, views.spaced(8));
        }
        Button trusted = views.button(activity.getString(R.string.host_manage_trusted), false);
        trusted.setOnClickListener(view -> showAccountTrust());
        content.addView(trusted, views.spaced(8));
        if (QuietDeskAccessibilityService.canLockScreen()) {
            Switch lock = new Switch(activity);
            lock.setText(activity.getString(R.string.host_lock_after_session));
            lock.setTextColor(ui.text);
            lock.setChecked(state.optBoolean("lockAfterSession"));
            lock.setOnCheckedChangeListener((button, checked) -> setIDValue("lockAfterSession", checked));
            content.addView(lock, views.spaced(8));
        }
        visibleIDPolicy = idPolicyKey(state);
        HostSharingViews.Details details = views.details(R.string.host_id_settings, content);
        settings = details;
        details.dialog.setOnDismissListener(ignored -> {
            if (settings == details) closeSettings();
        });
    }

    private static String idPolicyKey(JSONObject state) {
        return state.optString("restrictions") + "|" + state.optInt("minFixedPassword", 8) + "|" +
                state.optBoolean("allowsFixedPassword", true);
    }

    private void refreshIDPolicyDialog(JSONObject state) {
        if (settings == null || !settings.dialog.isShowing()) return;
        if (state == null || !visibleIDPolicy.equals(idPolicyKey(state))) {
            closeSettings();
            if (state != null) showIDSettings();
        }
    }

    private boolean activeEditor(android.content.DialogInterface dialog) {
        return dialog == editor && editor != null && editor.isShowing()
                && settings != null && settings.dialog.isShowing() && currentLogin();
    }

    private void addIDChoice(LinearLayout content, JSONObject state, int titleRes, String field, int[] labelRes, String[] values) {
        String title = activity.getString(titleRes);
        String[] labels = new String[labelRes.length];
        for (int i = 0; i < labels.length; i++) labels[i] = activity.getString(labelRes[i]);
        int current = java.util.Arrays.asList(values).indexOf(state.optString(field));
        Button button = views.button(title + (current >= 0 ? " · " + labels[current] : ""), false);
        button.setOnClickListener(view -> {
            JSONObject latest = account.state().optJSONObject("idConnect");
            if (latest == null) return;
            String[] options = labels.clone();
            boolean[] allowed = new boolean[values.length];
            for (int i = 0; i < values.length; i++) {
                String reason = HostIDListsDialog.restriction(activity, latest, field, values[i]);
                allowed[i] = reason.isEmpty();
                if (!allowed[i]) options[i] += "\n" + reason;
            }
            ArrayAdapter<String> choices = new ArrayAdapter<>(activity, android.R.layout.select_dialog_singlechoice, options) {
                @Override public boolean areAllItemsEnabled() { return false; }
                @Override public boolean isEnabled(int position) { return allowed[position]; }
                @Override public View getView(int position, View convertView, android.view.ViewGroup parent) {
                    View item = super.getView(position, convertView, parent);
                    item.setEnabled(allowed[position]);
                    if (item instanceof TextView text) text.setTextColor(allowed[position] ? ui.text : ui.muted);
                    return item;
                }
            };
            int selected = java.util.Arrays.asList(values).indexOf(latest.optString(field));
            editor = ui.alert().setTitle(title).setSingleChoiceItems(choices, selected, (dialog, option) -> {
                if (!activeEditor(dialog) || !allowed[option]) return;
                setIDValue(field, values[option]);
                if (editor == dialog) closeSettings();
            }).setNegativeButton(activity.getString(R.string.cancel), null).show();
        });
        content.addView(button, views.spaced(7));
    }

    private void setIDValue(String field, Object value) {
        if (!currentLogin() || settings == null) return;
        try {
            account.call("idconnect.set", new JSONObject().put(field, value), this::handleIDSetting);
        } catch (org.json.JSONException e) {
            Toast.makeText(activity, activity.getString(R.string.host_id_update_failed), Toast.LENGTH_SHORT).show();
        }
    }

    private void handleIDSetting(JSONObject result, String error) {
        if (!activity.isDestroyed() && !error.isEmpty()) Toast.makeText(activity, error, Toast.LENGTH_LONG).show();
    }

    private void showFixedPassword(boolean exists, int minimum) {
        LinearLayout content = views.dialogContent();
        EditText password = ui.input(activity.getString(R.string.host_password_length, minimum), "", InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
        password.setSaveEnabled(false);
        if (Build.VERSION.SDK_INT >= 26) password.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        content.addView(password);
        AlertDialog.Builder builder = ui.alert().setTitle(activity.getString(R.string.host_password)).setView(content)
                .setNegativeButton(activity.getString(R.string.cancel), null).setPositiveButton(activity.getString(R.string.hub_save), null);
        if (exists) builder.setNeutralButton(R.string.host_password_clear, (dialog, which) -> {
            if (activeEditor(dialog)) setFixedPassword("");
        });
        AlertDialog dialog = builder.create();
        editor = dialog;
        dialog.setOnDismissListener(ignored -> {
            password.getText().clear();
            if (editor == dialog) editor = null;
        });
        dialog.setOnShowListener(ignored -> dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(view -> {
            if (!activeEditor(dialog)) return;
            String value = password.getText().toString();
            if (value.trim().isEmpty()) { password.setError(activity.getString(R.string.host_password_required)); return; }
            setFixedPassword(value);
            dialog.dismiss();
        }));
        dialog.show();
    }

    private void setFixedPassword(String value) {
        if (!currentLogin() || settings == null) return;
        try {
            account.call("idconnect.setPassword", new JSONObject().put("password", value), this::handleIDSetting);
        } catch (org.json.JSONException e) {
            Toast.makeText(activity, activity.getString(R.string.host_password_update_failed), Toast.LENGTH_SHORT).show();
        }
    }

    private void showAccountTrust() {
        AccountHostTrustStore store = new AccountHostTrustStore(activity);
        AccountHostTrustStore.Owner owner = AccountHostTrustStore.Owner.fromState(account.state());
        if (!currentLogin() || owner == null) {
            Toast.makeText(activity, activity.getString(R.string.host_sign_in_first), Toast.LENGTH_SHORT).show();
            return;
        }
        LinearLayout content = views.dialogContent();
        List<AccountHostTrustStore.Viewer> viewers = store.viewers(owner);
        if (viewers.isEmpty()) {
            content.addView(ui.text(activity.getString(R.string.host_trust_empty), 14, ui.muted, false), views.spaced(8));
        }
        for (AccountHostTrustStore.Viewer viewer : viewers) {
            String label = activity.getString(R.string.host_trust_device_label, viewer.name(), groupedID(viewer.nid()));
            Button revoke = views.button(activity.getString(R.string.host_trust_revoke_device, label), false);
            revoke.setOnClickListener(view -> editor = ui.alert()
                    .setTitle(activity.getString(R.string.host_trust_revoke_title))
                    .setMessage(activity.getString(R.string.host_trust_revoke_detail, label))
                    .setNegativeButton(activity.getString(R.string.cancel), null)
                    .setPositiveButton(activity.getString(R.string.host_trust_revoke), (dialog, which) -> {
                        if (!activeEditor(dialog)) return;
                        AccountHostTrustStore.Owner current = AccountHostTrustStore.Owner.fromState(account.state());
                        if (!owner.equals(current) || !HostCaptureService.revokeAccountTrust(store, owner, viewer.id())) {
                            Toast.makeText(activity, activity.getString(R.string.host_trust_revoke_failed), Toast.LENGTH_SHORT).show();
                            return;
                        }
                        showAccountTrust();
                    }).show());
            content.addView(revoke, views.spaced(8));
        }
        settings.page(R.string.host_trusted_devices, content);
    }
}
