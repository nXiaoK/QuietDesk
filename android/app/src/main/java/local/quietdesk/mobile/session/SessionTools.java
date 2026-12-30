package local.quietdesk.mobile.session;

import android.app.AlertDialog;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.View;
import android.widget.FrameLayout;
import android.widget.TextView;
import android.widget.Toast;
import java.util.ArrayList;
import java.util.List;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.R;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/** Session-scoped voice, application selection, chat, recording and terminal tools. */
final class SessionTools {
    private final SessionActivity host;
    private final SessionState peer;
    SessionAudio sessionAudio;
    TextView talkButton;
    private static final int TALK_MIC_REQUEST = 370;
    CollaborationSurface collaboration;
    boolean applicationFocusLost;
    final RemoteApplicationPanel remoteApps;
    final SessionChatPanel chat = new SessionChatPanel();
    final MobileTerminal terminal;
    final TerminalPanel terminalPanel;
    TextView recordingBadge;
    private AlertDialog systemSummaryDialog;

    SessionTools(SessionActivity host) {
        this.host = host;
        this.peer = host.peer;
        remoteApps = new RemoteApplicationPanel(
            host, this::sendApplicationRequest, this::mayLaunchApplication, this::applicationChanged);
        terminal = new MobileTerminal(this::terminalGrant, this::transmitTerminal);
        terminalPanel = new TerminalPanel(host, terminal);
    }

    void buildVoiceControl() {
        talkButton = SessionWidgets.text(host, host.getString(R.string.session_talk_hold), 14, SessionPalette.LABEL, true);
        talkButton.setGravity(Gravity.CENTER);
        talkButton.setPadding(host.dp(14), 0, host.dp(14), 0);
        talkButton.setBackground(SessionWidgets.shape(host, SessionPalette.LAUNCHER, 20));
        talkButton.setFocusable(true);
        talkButton.setVisibility(View.GONE);
        talkButton.setOnTouchListener((view, event) -> {
            switch (event.getActionMasked()) {
                case MotionEvent.ACTION_DOWN -> beginTalk();
                case MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> sessionAudio.stopTalking();
                case MotionEvent.ACTION_MOVE -> {
                    if (event.getX() < 0 || event.getX() > view.getWidth()
                            || event.getY() < 0 || event.getY() > view.getHeight()) sessionAudio.stopTalking();
                }
            }
            return true;
        });
        talkButton.setOnFocusChangeListener((view, focused) -> { if (!focused) sessionAudio.stopTalking(); });
        FrameLayout.LayoutParams params = new FrameLayout.LayoutParams(-2, host.dp(48), Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL);
        params.bottomMargin = host.dp(12);
        host.scene.stageLayout.addView(talkButton, params);
        sessionAudio = new SessionAudio(host, () -> host.engine.sessionHandle, host.engine::sendCommandJson, talking -> {
            talkButton.setText(talking ? R.string.session_talk_active : R.string.session_talk_hold);
            talkButton.setSelected(talking);
        }, () -> {
            peer.remoteAudioEnabled = false;
            host.panel.refreshOperationsPage(true);
        });
    }

    boolean voiceAllowed(String lane) {
        return peer.connected && peer.collaborationCapabilities != null && peer.collaborationCapabilities.optBoolean(lane)
                && peer.sessionPermissions != null && peer.allows("view") && peer.allows(lane);
    }

    void refreshVoicePermissions() {
        boolean permitted = host.engine.started && peer.pictureReady && !host.scene.localWindow() && !host.panel.operationsVisible && voiceAllowed("talkToHost");
        if (!permitted) sessionAudio.stopTalking();
        talkButton.setVisibility(permitted ? View.VISIBLE : View.GONE);
        if (sessionAudio.isListening() && !voiceAllowed("talkToViewer")) sessionAudio.setListening(false);
    }

    void beginTalk() {
        if (!host.engine.started || !host.hasWindowFocus() || host.panel.operationsVisible || !voiceAllowed("talkToHost")) return;
        if (host.checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) != android.content.pm.PackageManager.PERMISSION_GRANTED) {
            host.requestPermissions(new String[] {android.Manifest.permission.RECORD_AUDIO}, TALK_MIC_REQUEST);
            return;
        }
        if (!sessionAudio.startTalking(peer.sessionPermissions.optLong("revision"))) {
            Toast.makeText(host, R.string.session_talk_unavailable, Toast.LENGTH_SHORT).show();
        }
    }

    boolean mayLaunchApplication() {
        return !host.access.exitRequested && peer.connected && (peer.pictureReady || remoteApps.needsSelection()) && !host.scene.localWindow()
                && peer.hostCanControl && peer.allows("input") && !peer.viewOnly;
    }

    boolean remoteApplicationsAvailable() {
        return peer.connected && (peer.pictureReady || remoteApps.needsSelection())
                && peer.sessionPermissions != null && peer.allows("view")
                && peer.collaborationCapabilities != null && peer.collaborationCapabilities.optBoolean("remoteApplication");
    }

    void showRequiredApplicationPicker() {
        if (host.engine.started && remoteApps.needsSelection() && remoteApplicationsAvailable() && !host.isDestroyed() && !host.isFinishing()) {
            remoteApps.show();
        }
    }

    private boolean sendApplicationRequest(String command) {
        return host.engine.sendCommandJson(command);
    }

    void applicationChanged() {
        if (!peer.connected || host.isDestroyed() || host.isFinishing()) return;
        if (remoteApps.blocksInput()) {
            host.files.screenshot.invalidate();
            host.input.discardImeText();
            host.gameKeys.clearGameKeys();
            collaboration.cancelGesture();
            host.input.touchController.cancelInteractions();
            host.input.touchController.releasePointerCaptureIfHeld();
            host.input.pointerControls.cancel();
            host.input.virtualMouse.cancel();
            host.input.clearAllStickyModifiers();
        }
        if (remoteApps.busy() && host.scene.applicationCover.getVisibility() != View.VISIBLE) host.input.touchController.resetZoom();
        host.scene.applicationCover.setVisibility(remoteApps.busy() ? View.VISIBLE : View.GONE);
        if (remoteApps.unfocused() && !applicationFocusLost && mayLaunchApplication()) {
            Toast.makeText(host, R.string.remote_apps_focus, Toast.LENGTH_LONG).show();
        }
        applicationFocusLost = remoteApps.unfocused();
        showRequiredApplicationPicker();
        host.input.touchController.updateCursorVisibility();
        host.scene.updateSessionChrome();
        host.scene.updateWindowDescription();
        host.panel.refreshOperationsPage(true);
    }

    void toggleRemoteAudio() {
        if (peer.supportsRemoteAudio && host.engine.sessionHandle != 0) {
            if (!sessionAudio.setSystem(!sessionAudio.wantsSystem())) showAudioFocusUnavailable();
            if (!sessionAudio.wantsSystem()) peer.remoteAudioEnabled = false;
            host.panel.refreshOperationsPage(true);
        }
    }

    void togglePeerVoice() {
        if (voiceAllowed("talkToViewer")) {
            if (!sessionAudio.setListening(!sessionAudio.isListening())) showAudioFocusUnavailable();
            host.panel.refreshOperationsPage(true);
        }
    }

    private void showAudioFocusUnavailable() {
        Toast.makeText(host, R.string.session_audio_focus_unavailable, Toast.LENGTH_SHORT).show();
    }

    private String terminalGrant() {
        if (!host.engine.started || !host.files.resumed || host.engine.sessionHandle == 0 || host.isFinishing() || host.isDestroyed()
                || !host.input.canInjectControl() || !"macos".equals(peer.hostPlatform)
                || peer.collaborationCapabilities == null || !peer.collaborationCapabilities.optBoolean("terminal")
                || peer.sessionPermissions == null || !peer.allows("view")) return null;
        return peer.sessionPermissions.optString("sessionID");
    }

    private boolean transmitTerminal(String message) {
        return host.engine.sendCommandJson(message);
    }

    void showRecordingRequest() {
        MobileUi.alert(host).setTitle(R.string.session_record_request)
                .setMessage(R.string.session_record_explain)
                .setNegativeButton(host.getString(R.string.cancel), null)
                .setPositiveButton(R.string.session_record_ask, (d, w) -> host.engine.sendCommandJson("{\"op\":\"startRecording\"}"))
                .show();
    }

    void showRecordingState(JSONObject event) {
        String recordingState = event.optString("state");
        String indicator = switch (recordingState) {
            case "pending" -> host.getString(R.string.session_record_pending);
            case "approved" -> host.getString(R.string.session_record_approved);
            case "writing" -> host.getString(R.string.session_record_writing);
            default -> null;
        };
        recordingBadge.setText(indicator);
        recordingBadge.setVisibility(indicator == null ? View.GONE : View.VISIBLE);
        if (indicator != null) recordingBadge.bringToFront();
        JSONArray segments = event.optJSONArray("segments");
        int count = segments == null ? 0 : segments.length();
        for (int index = 0; index < count; index++) host.files.addExportPath(segments.optString(index));
        String error = event.isNull("error") ? "" : event.optString("error");
        String result = switch (recordingState) {
            case "denied" -> host.getString(R.string.session_record_denied);
            case "failed", "stopped" -> count > 0 ? host.getString(R.string.session_record_complete, count) : host.getString(R.string.session_record_empty);
            default -> null;
        };
        if (result != null && host.engine.started) {
            String message = error.isEmpty() ? result : error + "\n" + result;
            if (count > 0) {
                MobileUi.alert(host).setTitle(R.string.session_record_end).setMessage(message)
                        .setNegativeButton(R.string.session_record_later, null)
                        .setPositiveButton(R.string.session_record_folder, (d, w) -> host.files.chooseReceivedFilesDirectory())
                        .show();
            } else {
                host.scene.showTransientMessage(message, SessionPalette.LABEL, 4000);
            }
        }
        host.panel.refreshOperationsPage(true);
    }

    void sendChatCommand(Boolean consent, String text) {
        try {
            JSONObject command = consent == null ? new JSONObject().put("op", "sendChat").put("text", text)
                    : new JSONObject().put("op", "chatConsent").put("allowed", consent);
            host.engine.sendCommandJson(command.toString());
        } catch (JSONException ignored) {}
    }

    void closeSystemSummary() {
        if (systemSummaryDialog != null) systemSummaryDialog.dismiss();
        systemSummaryDialog = null;
    }

    void showSystemSummary(JSONObject event) {
        closeSystemSummary();
        if (!host.engine.started || peer.sessionPermissions == null || !peer.allows("systemSummary")) return;
        JSONObject summary = event.optJSONObject("summary");
        String message;
        if (summary == null) {
            if (event.isNull("failure")) return;
            message = "denied".equals(event.optString("failure")) ? host.getString(R.string.session_summary_denied) : host.getString(R.string.session_summary_unavailable);
        } else {
            List<String> detail = new ArrayList<>();
            if (!summary.isNull("osVersion")) detail.add(host.getString(R.string.session_summary_os_version, summary.optString("osVersion")));
            if (!summary.isNull("architecture")) detail.add(host.getString(R.string.session_summary_architecture, summary.optString("architecture")));
            if (!summary.isNull("hardwareModel")) detail.add(host.getString(R.string.session_summary_hardware_model, summary.optString("hardwareModel")));
            if (!summary.isNull("logicalProcessors")) detail.add(host.getString(R.string.session_summary_logical_processors, summary.optInt("logicalProcessors")));
            if (!summary.isNull("memoryMib")) detail.add(host.getString(R.string.session_summary_memory_mib, summary.optInt("memoryMib")));
            message = String.join("\n", detail);
        }
        systemSummaryDialog = MobileUi.alert(host).setTitle(R.string.session_system_summary)
                .setMessage(message).setPositiveButton(R.string.session_close, null).show();
    }

    void onCollaborationCapabilities(JSONObject ev) {
        peer.collaborationCapabilities = ev;
        if (!terminal.allowed()) terminalPanel.close();
        collaboration.capabilities(ev);
        showRequiredApplicationPicker();
        refreshVoicePermissions();
        host.panel.refreshOperationsPage(true);
    }

    void onAudio(JSONObject ev) {
        boolean enabled = ev.optBoolean("enabled");
        sessionAudio.systemReply(enabled, ev.optBoolean("pending"));
        peer.remoteAudioEnabled = enabled && sessionAudio.wantsSystem();
        String err = ev.isNull("error") ? null : ev.optString("error", null);
        if (err != null && !err.isEmpty()) {
            Toast.makeText(host, host.getString(R.string.session_audio_error, err), Toast.LENGTH_SHORT).show();
        }
        host.scene.updatePanelStatus();
        host.panel.refreshOperationsPage(true);
    }
}
