package local.quietdesk.mobile.session;

import android.app.AlertDialog;
import android.content.Context;
import android.text.InputType;
import android.text.TextUtils;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.Toast;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.R;
import org.json.JSONException;
import org.json.JSONObject;

/** Session effects, lock and unlock, desktop actions and confirmed disconnect. */
final class SessionSecurity {
    private final SessionActivity host;
    private final SessionState peer;
    SessionEffectsMemory effectsMemory;
    String deviceMemoryKey;
    boolean savedUnlockPending;
    AlertDialog disconnectDialog;
    boolean exitRequested;
    Runnable exitLockTimeout;
    String exitLockRequest;

    SessionSecurity(SessionActivity host) {
        this.host = host;
        this.peer = host.peer;
    }

    /**
     * Leaves the session and says whether the host locked, when "lock on disconnect" is on. The host locks by
     * itself after the connection is gone, so the lock is asked for and acknowledged before leaving.
     */
    private void finishReportingLock() {
        if (exitRequested || host.isFinishing()) return;
        boolean lock = peer.connected && peer.supportsSessionLock && peer.effectLockOnDisconnect;
        exitLockRequest = lock ? java.util.UUID.randomUUID().toString() : null;
        boolean sent = lock && sendDesktopAction("lockScreen", exitLockRequest);
        exitRequested = true;
        host.scene.clearRotationRequest();
        if (!lock) {
            host.finish();
            return;
        }
        if (!sent) {
            finishWithLockReport(host.getString(R.string.exit_lock_uncertain), false);
            return;
        }
        disconnectDialog.setCancelable(false);
        disconnectDialog.setMessage(host.getString(R.string.exit_lock_waiting));
        disconnectDialog.getButton(AlertDialog.BUTTON_POSITIVE).setEnabled(false);
        disconnectDialog.getButton(AlertDialog.BUTTON_NEGATIVE).setEnabled(false);
        exitLockTimeout = () -> finishWithLockReport(host.getString(R.string.exit_lock_uncertain), false);
        host.uiHandler.postDelayed(exitLockTimeout, 2000);
    }

    void finishWithLockReport(String message, boolean confirmed) {
        if (exitLockTimeout != null) host.uiHandler.removeCallbacks(exitLockTimeout);
        exitLockTimeout = null;
        exitLockRequest = null;
        if (confirmed) setLockUnconfirmed(false);
        Toast.makeText(host.getApplicationContext(), message, Toast.LENGTH_LONG).show();
        host.finish();
    }

    void setLockUnconfirmed(boolean unconfirmed) {
        if (deviceMemoryKey == null) return;
        android.content.SharedPreferences preferences = host.getSharedPreferences("quietdesk_session_effects", Context.MODE_PRIVATE);
        if (unconfirmed) preferences.edit().putBoolean("lock_unconfirmed_" + deviceMemoryKey, true).apply();
        else preferences.edit().remove("lock_unconfirmed_" + deviceMemoryKey).apply();
    }

    void requestDisconnect() {
        if (exitRequested || host.isFinishing() || disconnectDialog != null) return;
        if (!peer.connected) {
            host.finish();
            return;
        }
        AlertDialog dialog = MobileUi.alert(host)
                .setTitle(host.getString(R.string.disconnect_prompt))
                .setMessage(host.getString(R.string.disconnect_detail, peer.currentHostName()))
                .setNegativeButton(host.getString(R.string.cancel), null)
                .setPositiveButton(host.getString(R.string.disconnect), null)
                .create();
        disconnectDialog = dialog;
        dialog.setOnDismissListener(d -> {
            if (disconnectDialog == dialog) disconnectDialog = null;
            if (!exitRequested && !host.isFinishing() && !host.isDestroyed() && !host.isInPictureInPictureMode()) host.scene.enterImmersiveFullscreen();
        });
        dialog.show();
        // Keep the confirmation window above the desktop until the activity actually leaves.
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> finishReportingLock());
    }

    void buildSecurityPage() {
        if (!peer.viewOnly && peer.supportsSessionEffects) {
            LinearLayout effects = SessionWidgets.card(host);
            SessionWidgets.addRow(effects, SessionWidgets.switchRow(host, host.getString(R.string.session_mute_host), peer.effectMuted,
                    value -> sendEffects(value, peer.effectPrivacy, peer.effectLockOnDisconnect, peer.effectDimBuiltIn)));
            SessionWidgets.addRow(effects, SessionWidgets.switchRow(host, host.getString(R.string.session_privacy_screen), peer.effectPrivacy,
                    value -> sendEffects(peer.effectMuted, value, peer.effectLockOnDisconnect, peer.effectDimBuiltIn)));
            boolean canToggleDim = (peer.supportsDisplayDimming && peer.builtInDisplayDimmable) || peer.effectDimBuiltIn;
            String dimSubtitle = !peer.supportsDisplayDimming
                    ? host.getString(R.string.session_dim_unsupported)
                    : (!peer.builtInDisplayDimmable && !peer.effectDimBuiltIn
                            ? host.getString(R.string.session_dim_unavailable)
                            : host.getString(R.string.session_dim_explain));
            SessionWidgets.addRow(effects, SessionWidgets.switchRow(host, host.getString(R.string.session_dim_screen), dimSubtitle,
                    peer.effectDimBuiltIn, canToggleDim,
                    value -> sendEffects(peer.effectMuted, peer.effectPrivacy, peer.effectLockOnDisconnect, value)));
            if (peer.supportsSessionLock) SessionWidgets.addRow(effects, SessionWidgets.switchRow(host, host.getString(R.string.session_lock_disconnect), peer.effectLockOnDisconnect,
                    value -> sendEffects(peer.effectMuted, peer.effectPrivacy, value, peer.effectDimBuiltIn)));
            host.panel.addBlock(effects);
        }
        LinearLayout actions = SessionWidgets.card(host);
        if (!host.tools.remoteApps.scoped() && peer.supportsSessionUnlock && host.input.canInjectControl()) SessionWidgets.addRow(actions,
                SessionWidgets.row(host, 0, host.getString(R.string.session_unlock_password), peer.remoteScreenLocked ? host.getString(R.string.session_locked) : null, true, this::showRemoteUnlockDialog));
        if (!host.tools.remoteApps.scoped() && peer.supportsSessionUnlock && host.input.canInjectControl() && deviceMemoryKey != null) {
            boolean saved = peer.store.secrets.loadUnlockPassword(deviceMemoryKey) != null;
            SessionWidgets.addRow(actions, SessionWidgets.switchRow(host, host.getString(R.string.session_unlock_auto), saved, enabled -> {
                if (enabled) {
                    showAutoUnlockDialog();
                } else {
                    peer.store.secrets.deleteUnlockPassword(deviceMemoryKey);
                    host.panel.refreshOperationsPage(true);
                }
            }));
            if (saved) SessionWidgets.addRow(actions, SessionWidgets.switchRow(host, host.getString(R.string.session_unlock_silent),
                    peer.store.secrets.unlocksWithoutAsking(deviceMemoryKey),
                    direct -> peer.store.secrets.setUnlocksWithoutAsking(deviceMemoryKey, direct)));
        }
        if (host.input.canInjectControl()) SessionWidgets.addRow(actions, SessionWidgets.row(host, 0, host.getString(R.string.session_type_password), null, true, this::showSecurePasswordDialog));
        if (actions.getChildCount() > 0) host.panel.addBlock(actions);
    }

    private void sendEffects(boolean muted, boolean privacy, boolean lock, boolean dim) {
        if (peer.viewOnly) return;
        boolean allowedLock = peer.supportsSessionLock && lock;
        boolean allowedDim = peer.supportsDisplayDimming && peer.builtInDisplayDimmable && dim;
        if (effectsMemory != null) {
            effectsMemory.requested(SessionEffectsMemory.flags(peer.effectMuted, peer.effectPrivacy, peer.effectLockOnDisconnect, peer.effectDimBuiltIn),
                    SessionEffectsMemory.flags(muted, privacy, allowedLock, allowedDim));
        }
        postEffects(muted, privacy, allowedLock, allowedDim);
    }

    void postEffects(boolean muted, boolean privacy, boolean lock, boolean dim) {
        try {
            JSONObject cmd = new JSONObject();
            cmd.put("op", "sessionEffects");
            cmd.put("muted", muted);
            cmd.put("privacy", privacy);
            cmd.put("lockOnDisconnect", lock);
            cmd.put("dimBuiltInDisplay", dim);
            host.engine.sendCommandJson(cmd.toString());
        } catch (JSONException ignored) {}
    }

    void buildSystemPage() {
        LinearLayout card = SessionWidgets.card(host);
        if (peer.supportsLockScreenAction) SessionWidgets.addRow(card, SessionWidgets.row(host, R.drawable.qd_session_lock, host.getString(R.string.session_lock_desktop), null, false, () -> {
            sendDesktopAction("lockScreen");
            host.panel.closeOperations();
        }));
        if (peer.supportsRestartSystem) SessionWidgets.addRow(card, SessionWidgets.row(host, R.drawable.qd_session_restart, host.getString(R.string.session_restart_system), null, false,
                () -> confirmSystemAction(true)));
        if (peer.supportsShutDownSystem) SessionWidgets.addRow(card, SessionWidgets.row(host, R.drawable.qd_session_power, host.getString(R.string.session_shutdown), null, false,
                () -> confirmSystemAction(false)));
        host.panel.addBlock(card);
    }

    private void confirmSystemAction(boolean restart) {
        MobileUi.alert(host)
                .setTitle(restart ? R.string.session_restart_title : R.string.session_shutdown_title)
                .setMessage(restart
                        ? host.getString(R.string.session_restart_detail)
                        : host.getString(R.string.session_shutdown_detail))
                .setNegativeButton(host.getString(R.string.cancel), null)
                .setPositiveButton(restart ? R.string.session_restart : R.string.session_shutdown, (dialog, which) -> {
                    if (sendDesktopAction(restart ? "restartSystem" : "shutDownSystem")) {
                        host.panel.closeOperations();
                        host.scene.showTransientMessage(restart ? host.getString(R.string.session_restart_sent) : host.getString(R.string.session_shutdown_sent), SessionPalette.LABEL, 2500);
                    }
                }).show();
    }

    boolean sendDesktopAction(String action) {
        return sendDesktopAction(action, null);
    }

    boolean sendDesktopAction(String action, String requestId) {
        if (host.tools.remoteApps.scoped()) return false;
        boolean supported = switch (action) {
            case "showDesktop" -> peer.supportsShowDesktop;
            case "lockScreen" -> peer.supportsLockScreenAction && peer.allows("power");
            case "restartSystem" -> peer.supportsRestartSystem && peer.allows("power");
            case "shutDownSystem" -> peer.supportsShutDownSystem && peer.allows("power");
            default -> peer.supportsDesktopActions;
        };
        if (supported && host.input.canInjectControl()) {
            try {
                JSONObject cmd = new JSONObject();
                cmd.put("op", "desktopAction");
                cmd.put("action", action);
                if (requestId != null) cmd.put("requestId", requestId);
                return host.engine.sendCommandJson(cmd.toString());
            } catch (Exception ignored) {
            }
        }
        return false;
    }

    private void sendUnlock(String password, boolean saved) {
        if (host.tools.remoteApps.scoped() || !host.input.canInjectControl()) return;
        try {
            JSONObject cmd = new JSONObject();
            cmd.put("op", "unlockSession");
            cmd.put("password", password);
            savedUnlockPending = saved;
            host.engine.sendCommandJson(cmd.toString());
        } catch (Exception ignored) {
        }
    }

    /** On a connection that finds the computer locked, unlocks with the saved password or asks first. */
    void offerSavedUnlock() {
        if (host.tools.remoteApps.scoped() || !peer.remoteScreenLocked || !peer.supportsSessionUnlock || !host.input.canInjectControl() || deviceMemoryKey == null) return;
        String password = peer.store.secrets.loadUnlockPassword(deviceMemoryKey);
        if (password == null) return;
        if (peer.store.secrets.unlocksWithoutAsking(deviceMemoryKey)) {
            sendUnlock(password, true);
            return;
        }
        MobileUi.alert(host)
                .setTitle(R.string.session_unlock_title)
                .setMessage(R.string.session_unlock_confirm)
                .setPositiveButton(R.string.session_unlock, (d, w) -> {
                    String current = peer.store.secrets.loadUnlockPassword(deviceMemoryKey);
                    if (current != null) sendUnlock(current, true);
                })
                .setNegativeButton(host.getString(R.string.cancel), null)
                .show();
    }

    private LinearLayout passwordForm(MobileUi ui, EditText field) {
        LinearLayout box = ui.vertical();
        int pad = host.dp(18);
        box.setPadding(pad, host.dp(12), pad, host.dp(4));
        box.addView(field);
        return box;
    }

    private EditText passwordInput(MobileUi ui, int hint) {
        return ui.input(host.getString(hint), "", InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
    }

    private void showAutoUnlockDialog() {
        MobileUi ui = new MobileUi(host);
        EditText input = passwordInput(ui, R.string.session_unlock_hint);
        ui.alert()
                .setTitle(R.string.session_unlock_auto)
                .setMessage(R.string.session_unlock_explain)
                .setView(passwordForm(ui, input))
                .setPositiveButton(R.string.session_save, (d, w) -> {
                    String password = input.getText().toString();
                    input.setText("");
                    if (!password.isEmpty()) {
                        try {
                            peer.store.secrets.saveUnlockPassword(deviceMemoryKey, password, false);
                        } catch (Exception error) {
                            Toast.makeText(host, R.string.session_unlock_save_failed, Toast.LENGTH_SHORT).show();
                        }
                    }
                })
                .setOnDismissListener(d -> host.panel.refreshOperationsPage(true))
                .show();
    }

    private void showRemoteUnlockDialog() {
        MobileUi ui = new MobileUi(host);
        EditText pwdInput = passwordInput(ui, R.string.session_unlock_hint);
        ui.alert()
                .setTitle(R.string.session_unlock_remote)
                .setView(passwordForm(ui, pwdInput))
                .setPositiveButton(R.string.session_unlock, (d, w) -> {
                    String pwd = pwdInput.getText().toString();
                    pwdInput.setText("");
                    if (!pwd.isEmpty()) sendUnlock(pwd, false);
                })
                .setNegativeButton(host.getString(R.string.cancel), null)
                .show();
    }

    private void showSecurePasswordDialog() {
        MobileUi ui = new MobileUi(host);
        EditText pwdInput = passwordInput(ui, R.string.session_typing_hint);
        LinearLayout box = passwordForm(ui, pwdInput);
        CheckBox enterBox = ui.checkbox(R.string.session_typing_return, true);
        box.addView(enterBox);

        ui.alert()
                .setTitle(R.string.session_typing_title)
                .setView(box)
                .setPositiveButton(R.string.session_typing_now, (d, w) -> {
                    String secret = pwdInput.getText().toString();
                    pwdInput.setText("");
                    if (!secret.isEmpty()) {
                        host.input.handleCommittedImeText(secret, enterBox.isChecked());
                    }
                })
                .setNegativeButton(host.getString(R.string.cancel), null)
                .show();
    }

    void onSessionEffects(JSONObject ev) {
        peer.effectMuted = ev.optBoolean("muted", false);
        peer.effectPrivacy = ev.optBoolean("privacy", false);
        host.scene.updateNotices();
        host.scene.updatePanelStatus();
        peer.effectLockOnDisconnect = ev.optBoolean("lockOnDisconnect", false);
        peer.effectDimBuiltIn = ev.optBoolean("dimBuiltInDisplay", false);
        setLockUnconfirmed(peer.effectLockOnDisconnect);
        if (effectsMemory != null) {
            effectsMemory.confirmed(SessionEffectsMemory.flags(peer.effectMuted, peer.effectPrivacy, peer.effectLockOnDisconnect, peer.effectDimBuiltIn));
        }
        String err = ev.isNull("error") ? null : ev.optString("error", null);
        if (err != null && !err.isEmpty()) {
            host.scene.showTransientMessage(host.getString(R.string.session_mode_error, err), SessionPalette.LABEL, 5000);
        }
        host.panel.refreshOperationsPage(true);
    }

    void onSessionUnlock(JSONObject ev) {
        String outcome = ev.optString("outcome", "");
        String err = ev.isNull("error") ? null : ev.optString("error", null);
        if ("unlocked".equals(outcome) || "notLocked".equals(outcome)) {
            peer.remoteScreenLocked = false;
            Toast.makeText(host, R.string.session_unlocked, Toast.LENGTH_SHORT).show();
        } else if (savedUnlockPending) {
            Toast.makeText(host, R.string.session_unlock_saved_failed, Toast.LENGTH_LONG).show();
        } else if (err != null && !err.isEmpty()) {
            Toast.makeText(host, host.getString(R.string.session_unlock_error, err), Toast.LENGTH_SHORT).show();
        }
        savedUnlockPending = false;
        host.panel.refreshOperationsPage(true);
    }

    void onDesktopAction(JSONObject ev) {
        String err = ev.isNull("error") ? null : ev.optString("error", null);
        String outcome = ev.optString("powerOutcome", "");
        if (exitLockTimeout != null) {
            if (!ev.optString("requestId", "").equals(exitLockRequest)) return;
            if ("submitted".equals(outcome) && TextUtils.isEmpty(err)) {
                finishWithLockReport(host.getString(R.string.exit_lock_accepted), true);
            } else {
                boolean rejected = "denied".equals(outcome) || "failed".equals(outcome);
                finishWithLockReport(host.getString(rejected ? R.string.exit_lock_rejected : R.string.exit_lock_uncertain), false);
            }
            return;
        }
        String message = switch (outcome) {
            case "submitted" -> host.getString(R.string.session_power_submitted);
            case "denied" -> host.getString(R.string.session_power_denied);
            case "failed" -> host.getString(R.string.session_power_failed);
            case "unconfirmed" -> host.getString(R.string.session_power_unconfirmed);
            default -> err == null ? null : host.getString(R.string.session_action_failed);
        };
        if (message != null) {
            host.scene.showTransientMessage(err == null ? message : err, SessionPalette.LABEL, 5000);
        }
    }
}
