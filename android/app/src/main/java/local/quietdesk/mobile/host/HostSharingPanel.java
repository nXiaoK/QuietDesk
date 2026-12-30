package local.quietdesk.mobile.host;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.media.projection.MediaProjectionManager;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.provider.Settings;
import android.view.Gravity;
import android.view.View;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.Switch;
import android.widget.TextView;
import android.widget.Toast;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.account.AccountManager;
import local.quietdesk.mobile.account.SessionNotesScope;
import org.json.JSONObject;

/** The Share tab owns the permission prompts and subscriptions only while
 * visible. Screen capture remains owned by the foreground service. */
public final class HostSharingPanel implements HostCaptureService.SnapshotListener {
    private final Activity activity;
    private final boolean personal;
    private boolean started;
    public static final String EXTRA_PERSONAL_ASSISTANCE = "personal_assistance";
    private static final int REQ_MEDIA_PROJECTION = 4101;
    private static final int REQ_RECORD_AUDIO = 4102;
    private static final int REQ_POST_NOTIFICATIONS = 4103;

    private final AccountManager account;
    private HostSharingViews views;
    private HostIdentityPanel identity;
    private HostConnectionInfo connection;
    private HostApprovals approvals;
    private AlertDialog controlDialog;
    private AlertDialog guideDialog;
    private final AccountManager.Listener accountListener = (state, failure) -> {
        if (!started) return;
        identity.accountChanged(state);
        approvals.accountChanged();
        renderSnapshot(HostCaptureService.currentSnapshot());
    };
    private MobileUi ui;
    private boolean desiredAllowControl = true;
    private boolean desiredAudioEnabled = false;

    private TextView statusBadge;
    private TextView sharingTitle;
    private TextView viewerBanner;
    private Button disconnectViewerBtn;
    private Button summaryPermissionBtn;
    private Button sessionNoteBtn;
    private HostCaptureService.SessionNoteConsent pendingNoteConsent;
    private Button sessionChatBtn;
    private Button sessionRecordingBtn;
    private Button toggleShareBtn;

    private TextView a11yStatusText;
    private TextView audioStatusText;
    private Switch shareAudioSwitch;
    private boolean refreshingAudioSwitch;

    private boolean resumed;
    private boolean pendingAccountSharing;
    private boolean pendingAssistControl;

    public HostSharingPanel(Activity owner, boolean personal, Bundle savedInstanceState) {
        this.activity = owner;
        this.personal = personal;
        account = AccountManager.get(activity);
        pendingAccountSharing = savedInstanceState != null
                && savedInstanceState.getBoolean(HostCaptureService.EXTRA_ACCOUNT_SHARING);
        pendingAssistControl = savedInstanceState != null
                && savedInstanceState.getBoolean(HostCaptureService.EXTRA_ALLOW_CONTROL);
        HostCaptureService.HostSnapshot snap = HostCaptureService.currentSnapshot();
        desiredAllowControl = savedInstanceState == null || snap.sharing
                ? snap.allowControl : savedInstanceState.getBoolean("host_control", snap.allowControl);
        desiredAudioEnabled = savedInstanceState == null || snap.sharing
                ? snap.audioEnabled : savedInstanceState.getBoolean("host_audio", snap.audioEnabled);
    }

    public void start() {
        if (started) return;
        started = true;
        HostCaptureService.addListener(this);
        account.addListener(accountListener);
        if (account.willRestore()) account.ensureStarted();
        refreshPermissionState();
    }

    public void resume() {
        if (resumed) return;
        resumed = true;
        renderSnapshot(HostCaptureService.currentSnapshot());
    }

    public void pause() {
        if (!resumed) return;
        resumed = false;
        closeDetails();
        approvals.close();
    }

    private void closeDetails() {
        if (guideDialog != null) guideDialog.dismiss();
        guideDialog = null;
        if (controlDialog != null) controlDialog.dismiss();
        controlDialog = null;
        identity.close();
        connection.close();
    }

    public void stop() {
        pause();
        if (!started) return;
        started = false;
        HostCaptureService.closeSessionChat();
        HostCaptureService.removeListener(this);
        account.removeListener(accountListener);
    }

    public void save(Bundle state) {
        state.putBoolean(EXTRA_PERSONAL_ASSISTANCE, personal);
        state.putBoolean("host_control", desiredAllowControl);
        state.putBoolean("host_audio", desiredAudioEnabled);
        state.putBoolean(HostCaptureService.EXTRA_ACCOUNT_SHARING, pendingAccountSharing);
        state.putBoolean(HostCaptureService.EXTRA_ALLOW_CONTROL, pendingAssistControl);
    }

    @Override
    public void onSnapshot(HostCaptureService.HostSnapshot snap) {
        if (!started) return;
        renderSnapshot(snap);
    }

    public void mount(LinearLayout content, MobileUi style) {
        ui = style;
        views = new HostSharingViews(activity, ui);
        identity = new HostIdentityPanel(views, account);
        connection = new HostConnectionInfo(views, account, () -> renderSnapshot(HostCaptureService.currentSnapshot()));
        approvals = new HostApprovals(views, account);

        TextView heading = ui.text(activity.getString(R.string.share_screen), 32, ui.text, true);
        if (Build.VERSION.SDK_INT >= 28) heading.setAccessibilityHeading(true);
        content.addView(heading, views.spaced(8));

        LinearLayout sharingCard = views.card(19, 15);
        statusBadge = ui.text("", 12, ui.muted, true);
        statusBadge.setPadding(ui.dp(9), ui.dp(4), ui.dp(9), ui.dp(4));
        sharingCard.addView(statusBadge, new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT));

        sharingTitle = ui.text("", 20, ui.text, true);
        sharingCard.addView(sharingTitle, views.spaced(10));

        viewerBanner = ui.text("", 13, ui.muted, false);
        viewerBanner.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        sharingCard.addView(viewerBanner, views.spaced(3));

        LinearLayout actions = new LinearLayout(activity);
        actions.setGravity(Gravity.CENTER_VERTICAL);
        toggleShareBtn = views.button(activity.getString(R.string.start_sharing), true);
        toggleShareBtn.setOnClickListener(v -> {
            if (HostCaptureService.isSharingActive()) {
                stopSharingService();
            } else {
                if (personalAssistance()) showPersonalConsent();
                else requestStartSharing();
            }
        });
        actions.addView(toggleShareBtn, new LinearLayout.LayoutParams(0, -2, 1f));

        disconnectViewerBtn = views.button(activity.getString(R.string.disconnect_device), false);
        disconnectViewerBtn.setVisibility(View.GONE);
        disconnectViewerBtn.setOnClickListener(v -> HostCaptureService.disconnectCurrentViewer());
        LinearLayout.LayoutParams disconnectParams = new LinearLayout.LayoutParams(0, -2, 1f);
        disconnectParams.setMarginStart(ui.dp(8));
        actions.addView(disconnectViewerBtn, disconnectParams);
        summaryPermissionBtn = views.button(activity.getString(R.string.allow_summary), false);
        summaryPermissionBtn.setVisibility(View.GONE);
        summaryPermissionBtn.setOnClickListener(v -> {
            HostCaptureService.SummaryPermission permission = HostCaptureService.currentSummaryPermission();
            if (permission != null) HostCaptureService.setSummaryPermission(permission, !permission.allowed());
        });
        sharingCard.addView(actions, views.spaced(12));
        sharingCard.addView(summaryPermissionBtn, views.spaced(8));
        sessionNoteBtn = views.button(activity.getString(R.string.host_note_allow), false);
        sessionNoteBtn.setVisibility(View.GONE);
        sessionNoteBtn.setOnClickListener(v -> allowSessionNote());
        sharingCard.addView(sessionNoteBtn, views.spaced(8));
        sessionChatBtn = views.button(activity.getString(R.string.op_chat), false);
        sessionChatBtn.setVisibility(View.GONE);
        sessionChatBtn.setOnClickListener(v -> HostCaptureService.showSessionChat(activity));
        sharingCard.addView(sessionChatBtn, views.spaced(8));
        sessionRecordingBtn = views.button(activity.getString(R.string.view_recording_request), false);
        sessionRecordingBtn.setVisibility(View.GONE);
        sessionRecordingBtn.setOnClickListener(v -> showRecordingNotice());
        sharingCard.addView(sessionRecordingBtn, views.spaced(8));
        content.addView(sharingCard, views.spaced(16));

        LinearLayout assist = ui.horizontal();
        Button help = views.button(activity.getString(R.string.workspace_assist), false);
        help.setOnClickListener(v -> activity.startActivity(new Intent(activity, local.quietdesk.mobile.session.AssistanceActivity.class)));
        Button camera = views.button(activity.getString(R.string.workspace_camera), false);
        camera.setOnClickListener(v -> activity.startActivity(new Intent(activity, local.quietdesk.mobile.session.FieldCameraActivity.class)));
        assist.addView(help, new LinearLayout.LayoutParams(0, -2, 1));
        LinearLayout.LayoutParams cameraLayout = new LinearLayout.LayoutParams(0, -2, 1);
        cameraLayout.setMarginStart(ui.dp(8));
        assist.addView(camera, cameraLayout);
        content.addView(assist, views.spaced(12));

        identity.mount(content);

        views.addSectionTitle(content, activity.getString(R.string.sharing_permissions));
        LinearLayout permissions = views.card(17, 0);
        LinearLayout controlRow = views.actionRow();
        LinearLayout controlText = ui.vertical();
        controlText.addView(ui.text(activity.getString(R.string.remote_control), 15, ui.text, true));
        a11yStatusText = ui.text("", 12, ui.muted, false);
        controlText.addView(a11yStatusText, views.spaced(2));
        controlRow.addView(controlText, new LinearLayout.LayoutParams(0, -2, 1f));
        views.addChevron(controlRow);
        controlRow.setOnClickListener(v -> showControlSettings());
        permissions.addView(controlRow);
        View divider = new View(activity);
        divider.setBackgroundColor(ui.line);
        permissions.addView(divider, new LinearLayout.LayoutParams(-1, ui.dp(1)));

        LinearLayout audioRow = new LinearLayout(activity);
        audioRow.setGravity(Gravity.CENTER_VERTICAL);
        audioRow.setPadding(ui.dp(12), ui.dp(3), ui.dp(12), ui.dp(3));
        LinearLayout audioText = ui.vertical();
        audioText.addView(ui.text(activity.getString(R.string.share_audio), 15, ui.text, true));
        audioStatusText = ui.text("", 12, ui.muted, false);
        audioText.addView(audioStatusText, views.spaced(2));
        audioRow.addView(audioText, new LinearLayout.LayoutParams(0, -2, 1f));
        shareAudioSwitch = new Switch(activity);
        shareAudioSwitch.setContentDescription(activity.getString(R.string.share_audio));
        shareAudioSwitch.setMinHeight(ui.dp(48));
        shareAudioSwitch.setMinWidth(ui.dp(48));
        shareAudioSwitch.setChecked(desiredAudioEnabled);
        shareAudioSwitch.setOnCheckedChangeListener((button, checked) -> {
            if (refreshingAudioSwitch) {
                return;
            }
            if (checked && activity.checkSelfPermission(Manifest.permission.RECORD_AUDIO)
                    != PackageManager.PERMISSION_GRANTED) {
                updateAudioStatus(HostCaptureService.currentSnapshot());
                activity.requestPermissions(new String[]{Manifest.permission.RECORD_AUDIO}, REQ_RECORD_AUDIO);
                return;
            }
            desiredAudioEnabled = checked;
            updateAudioStatus(HostCaptureService.currentSnapshot());
        });
        audioRow.addView(shareAudioSwitch);
        permissions.addView(audioRow);
        content.addView(permissions, views.spaced(8));

        connection.mount(content);

        renderSnapshot(HostCaptureService.currentSnapshot());
    }

    private void showControlSettings() {
        LinearLayout content = views.dialogContent();
        boolean settingOn = QuietDeskAccessibilityService.isSettingChecked(activity);
        boolean serviceLive = QuietDeskAccessibilityService.isServiceConnected();
        String message;
        if (serviceLive) {
            message = activity.getString(R.string.accessibility_connected_help);
        } else if (settingOn) {
            message = activity.getString(R.string.accessibility_disconnected_help);
        } else {
            message = activity.getString(R.string.view_only_help);
        }
        content.addView(ui.text(message, 14, ui.muted, false));

        Switch allow = new Switch(activity);
        allow.setText(activity.getString(R.string.allow_control));
        allow.setTextColor(ui.text);
        allow.setMinHeight(ui.dp(48));
        allow.setChecked(desiredAllowControl);
        allow.setOnCheckedChangeListener((button, checked) -> {
            desiredAllowControl = checked;
            HostCaptureService.setAllowControlLive(checked);
            refreshPermissionState();
        });
        content.addView(allow, views.spaced(8));
        Button settings = views.button(activity.getString(R.string.accessibility_settings), true);
        content.addView(settings, views.spaced(8));
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            Button guide = views.button(activity.getString(R.string.restricted_guide), false);
            guide.setOnClickListener(v -> showRestrictedSettingsGuide());
            content.addView(guide, views.spaced(8));
        }
        controlDialog = views.details(R.string.remote_control, content).dialog;
        settings.setOnClickListener(v -> {
            controlDialog.dismiss();
            openAccessibilitySettings();
        });
    }

    private void openAccessibilitySettings() {
        try {
            activity.startActivity(new Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS));
        } catch (Exception e) {
            Toast.makeText(activity, activity.getString(R.string.host_accessibility_failed), Toast.LENGTH_SHORT).show();
        }
    }

    private boolean personalAssistance() {
        return personal;
    }

    private void showPersonalConsent() {
        AlertDialog.Builder dialog = MobileUi.alert(activity)
                .setTitle(R.string.assist_share_personal)
                .setMessage(R.string.assist_share_personal_detail)
                .setNegativeButton(android.R.string.cancel, null)
                .setPositiveButton(R.string.assist_view_only, (d, w) -> startPersonalSharing(false));
        if (QuietDeskAccessibilityService.isServiceConnected()) {
            dialog.setNeutralButton(R.string.assist_share_with_control, (d, w) -> startPersonalSharing(true));
        }
        dialog.show();
    }

    private void startPersonalSharing(boolean control) {
        pendingAssistControl = control;
        requestStartSharing();
    }

    private void requestStartSharing() {
        if (connection.pairingCode().isEmpty() && account.willRestore() && account.state().optString("phase").isEmpty()) {
            Toast.makeText(activity, activity.getString(R.string.host_account_loading), Toast.LENGTH_LONG).show();
            return;
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU
                && activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS)
                        != PackageManager.PERMISSION_GRANTED) {
            activity.requestPermissions(
                    new String[]{Manifest.permission.POST_NOTIFICATIONS}, REQ_POST_NOTIFICATIONS);
            return;
        }
        requestMediaProjection();
    }

    private void requestMediaProjection() {
        MediaProjectionManager mgr =
                (MediaProjectionManager) activity.getSystemService(Context.MEDIA_PROJECTION_SERVICE);
        if (mgr == null) {
            Toast.makeText(activity, activity.getString(R.string.projection_unavailable), Toast.LENGTH_LONG).show();
            return;
        }
        pendingAccountSharing = account.signedIn();
        activity.startActivityForResult(mgr.createScreenCaptureIntent(), REQ_MEDIA_PROJECTION);
    }

    private void stopSharingService() {
        Intent stop = new Intent(activity, HostCaptureService.class);
        stop.setAction(HostCaptureService.ACTION_STOP);
        activity.startService(stop);
    }

    public void onActivityResult(int requestCode, int resultCode, Intent data) {
        if (requestCode == REQ_MEDIA_PROJECTION) {
            if (resultCode == Activity.RESULT_OK && data != null && !HostCaptureService.isSharingActive()) {
                Intent svc = new Intent(activity, HostCaptureService.class);
                svc.setAction(HostCaptureService.ACTION_START);
                svc.putExtra(HostCaptureService.EXTRA_RESULT_CODE, resultCode);
                svc.putExtra(HostCaptureService.EXTRA_RESULT_DATA, data);
                boolean personal = personalAssistance();
                if (personal) desiredAllowControl = pendingAssistControl;
                svc.putExtra(EXTRA_PERSONAL_ASSISTANCE, personal);
                svc.putExtra(HostCaptureService.EXTRA_ALLOW_CONTROL, desiredAllowControl);
                svc.putExtra(HostCaptureService.EXTRA_AUDIO_ENABLED, desiredAudioEnabled);
                svc.putExtra(HostCaptureService.EXTRA_PAIRING_CODE, connection.pairingCode());
                svc.putExtra(HostCaptureService.EXTRA_ACCOUNT_SHARING, pendingAccountSharing);
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    activity.startForegroundService(svc);
                } else {
                    activity.startService(svc);
                }
            } else {
                Toast.makeText(activity, activity.getString(R.string.projection_denied), Toast.LENGTH_SHORT).show();
            }
            pendingAccountSharing = false;
            pendingAssistControl = false;
        }
    }

    public void onRequestPermissionsResult(int requestCode, int[] grantResults) {
        if (requestCode == REQ_POST_NOTIFICATIONS) {
            // MediaProjection presents a separate system prompt and has its own stop affordance.
            if (!activity.isFinishing() && !HostCaptureService.isSharingActive()) requestMediaProjection();
        }
        if (requestCode == REQ_RECORD_AUDIO) {
            boolean granted = grantResults.length > 0
                    && grantResults[0] == PackageManager.PERMISSION_GRANTED;
            desiredAudioEnabled = granted;
            updateAudioStatus(HostCaptureService.currentSnapshot());
            if (!granted) {
                Toast.makeText(
                        activity,
                        activity.getString(R.string.audio_denied),
                        Toast.LENGTH_SHORT)
                        .show();
            }
        }
    }

    private void showRecordingNotice() {
        HostCaptureService.RecordingNotice notice = HostCaptureService.currentRecordingNotice();
        if (notice == null) return;
        if (notice.approved()) {
            HostCaptureService.answerRecording(notice, false);
            return;
        }
        MobileUi.alert(activity).setTitle(activity.getString(R.string.recording_title))
                .setMessage(activity.getString(R.string.recording_detail))
                .setNegativeButton(activity.getString(R.string.deny), (d, w) -> HostCaptureService.answerRecording(notice, false))
                .setPositiveButton(activity.getString(R.string.allow_recording), (d, w) -> HostCaptureService.answerRecording(notice, true))
                .show();
    }

    private boolean canAllowNote(SessionNotesScope scope, HostCaptureService.SessionNoteConsent consent) {
        return !personalAssistance() && scope != null && consent != null
                && scope.epoch() == consent.epoch() && scope.account().equals(consent.account())
                && scope.online(account.state());
    }

    private void allowSessionNote() {
        SessionNotesScope scope = SessionNotesScope.from(account.state());
        HostCaptureService.SessionNoteConsent consent = HostCaptureService.currentSessionNoteConsent();
        if (!canAllowNote(scope, consent) || consent.equals(pendingNoteConsent) || HostCaptureService.noteDecision(consent) != null) return;
        pendingNoteConsent = consent;
        renderSnapshot(HostCaptureService.currentSnapshot());
        scope.call(account, "allow", consent.session(), null, (reply, error) -> {
            if (error.isEmpty()) {
                HostCaptureService.recordNoteDecision(scope, consent.session(), HostCaptureService.SessionNoteDecision.APPROVED);
            }
            if (!consent.equals(pendingNoteConsent)) return;
            pendingNoteConsent = null;
            if (activity.isFinishing() || activity.isDestroyed() || !scope.online(account.state())) return;
            Toast.makeText(activity, error.isEmpty() ? activity.getString(R.string.host_note_authorized) : error, Toast.LENGTH_SHORT).show();
            renderSnapshot(HostCaptureService.currentSnapshot());
        });
    }

    private void renderSnapshot(HostCaptureService.HostSnapshot snap) {
        connection.render(snap);
        statusBadge.setText(snap.sharing ? activity.getString(R.string.sharing_now) : activity.getString(R.string.not_sharing));
        statusBadge.setTextColor(snap.sharing ? ui.success : ui.muted);
        int activeBackground = ui.dark ? 0xFF234635 : 0xFFE4F4ED;
        statusBadge.setBackground(ui.background(snap.sharing ? activeBackground : ui.page, 16, 0));
        toggleShareBtn.setText(snap.sharing ? activity.getString(R.string.stop_sharing) : activity.getString(R.string.start_sharing));
        if (snap.sharing) {
            views.styleButton(toggleShareBtn, ui.danger, ui.surface, ui.danger);
        } else {
            views.styleButton(toggleShareBtn, Color.WHITE, MobileUi.BLUE, 0);
        }

        boolean hasViewer = snap.sharing && snap.viewerConnected;
        disconnectViewerBtn.setVisibility(hasViewer ? View.VISIBLE : View.GONE);
        HostCaptureService.SessionNoteConsent note = HostCaptureService.currentSessionNoteConsent();
        boolean offerNote = hasViewer && canAllowNote(SessionNotesScope.from(account.state()), note);
        sessionNoteBtn.setVisibility(offerNote ? View.VISIBLE : View.GONE);
        HostCaptureService.SessionNoteDecision decision = HostCaptureService.noteDecision(note);
        String noteAction = activity.getString(R.string.host_note_allow);
        if (decision == HostCaptureService.SessionNoteDecision.APPROVED) noteAction = activity.getString(R.string.host_note_submitted);
        if (decision == HostCaptureService.SessionNoteDecision.REVOKED) noteAction = activity.getString(R.string.host_note_revoked);
        sessionNoteBtn.setText(noteAction);
        sessionNoteBtn.setEnabled(offerNote && decision == null && !note.equals(pendingNoteConsent));
        sessionChatBtn.setVisibility(hasViewer && HostCaptureService.hasSessionChat() ? View.VISIBLE : View.GONE);
        HostCaptureService.RecordingNotice recording = HostCaptureService.currentRecordingNotice();
        sessionRecordingBtn.setVisibility(hasViewer && recording != null ? View.VISIBLE : View.GONE);
        if (recording != null) sessionRecordingBtn.setText(recording.approved() ? activity.getString(R.string.stop_remote_recording) : activity.getString(R.string.view_recording_request));
        HostCaptureService.SummaryPermission summary = HostCaptureService.currentSummaryPermission();
        summaryPermissionBtn.setVisibility(hasViewer && summary != null ? View.VISIBLE : View.GONE);
        if (summary != null) {
            summaryPermissionBtn.setText(summary.allowed() ? activity.getString(R.string.revoke_summary) : activity.getString(R.string.allow_summary));
        }
        if (hasViewer) {
            String name = snap.viewerName == null ? "" : snap.viewerName.trim();
            sharingTitle.setText(name.isEmpty() ? activity.getString(R.string.remote_connected) : activity.getString(R.string.device_connected, name));
            boolean controlLive = HostCaptureService.isRemoteControlAllowed();
            String detail = controlLive ? activity.getString(R.string.session_control) : activity.getString(R.string.session_view);
            if (recording != null) {
                detail += "\n" + activity.getString(recording.approved() ? R.string.host_recording_allowed : R.string.host_recording_requested);
            }
            if (snap.streamSummary != null && !snap.streamSummary.isEmpty()) {
                detail += "\n" + snap.streamSummary;
            }
            viewerBanner.setText(detail);
        } else {
            sharingTitle.setText(snap.sharing ? activity.getString(R.string.wait_remote) : activity.getString(R.string.share_this_device));
            if (snap.lastError != null && !snap.lastError.isEmpty()) {
                viewerBanner.setText(snap.lastError);
            } else if (account.signedIn() && connection.pairingCode().isEmpty()) {
                JSONObject settings = account.state().optJSONObject("settings");
                JSONObject id = account.state().optJSONObject("idConnect");
                JSONObject server = account.state().optJSONObject("server");
                JSONObject features = server == null ? null : server.optJSONObject("features");
                String permission = id == null ? "" : id.optString("permission");
                if (features != null && features.optBoolean("idConnect")
                        && ("all".equals(permission) || "confirm".equals(permission))) {
                    viewerBanner.setText(activity.getString(R.string.host_id_without_pairing));
                } else {
                    viewerBanner.setText(settings != null && !settings.optBoolean("accountDirect")
                            ? activity.getString(R.string.host_account_direct_off)
                            : activity.getString(R.string.host_pairing_required));
                }
            } else {
                viewerBanner.setText(snap.sharing
                        ? activity.getString(R.string.workspace_share_ready)
                        : activity.getString(R.string.workspace_share_hint));
            }
        }

        refreshPermissionState();
        if (resumed) {
            if (HostApprovals.pending(snap)) closeDetails();
            approvals.render(snap);
        }
    }

    private void refreshPermissionState() {
        HostCaptureService.HostSnapshot snap = HostCaptureService.currentSnapshot();
        boolean settingOn = QuietDeskAccessibilityService.isSettingChecked(activity);
        boolean serviceLive = QuietDeskAccessibilityService.isServiceConnected();
        if (!serviceLive) {
            a11yStatusText.setText(settingOn ? activity.getString(R.string.accessibility_pending) : activity.getString(R.string.accessibility_off));
        } else if (!(snap.sharing ? snap.allowControl : desiredAllowControl)) {
            a11yStatusText.setText(activity.getString(R.string.view_only));
        } else if (snap.sharing && !HostCaptureService.isRemoteControlAllowed()) {
            a11yStatusText.setText(activity.getString(R.string.control_paused));
        } else {
            a11yStatusText.setText(snap.sharing ? activity.getString(R.string.control_live) : activity.getString(R.string.accessibility_connected));
        }
        boolean controlLive = snap.sharing && HostCaptureService.isRemoteControlAllowed();
        a11yStatusText.setTextColor(controlLive ? ui.success : ui.muted);
        updateAudioStatus(snap);
    }

    private void updateAudioStatus(HostCaptureService.HostSnapshot snap) {
        boolean granted = activity.checkSelfPermission(Manifest.permission.RECORD_AUDIO)
                == PackageManager.PERMISSION_GRANTED;
        refreshingAudioSwitch = true;
        shareAudioSwitch.setChecked(desiredAudioEnabled && granted);
        refreshingAudioSwitch = false;
        if (snap.sharing) {
            boolean audioAvailable = granted && snap.audioEnabled;
            String summary = audioAvailable ? activity.getString(R.string.host_audio_on) : activity.getString(R.string.host_audio_off);
            if ((desiredAudioEnabled && granted) != audioAvailable) {
                summary = activity.getString(R.string.host_audio_pending, summary);
            }
            audioStatusText.setText(summary);
        } else {
            audioStatusText.setText(granted ? "" : activity.getString(R.string.audio_permission_required));
        }
        audioStatusText.setVisibility(audioStatusText.length() == 0 ? View.GONE : View.VISIBLE);
    }

    private void showRestrictedSettingsGuide() {
        String guide = activity.getString(R.string.host_accessibility_guide);
        guideDialog = ui.alert()
                .setTitle(activity.getString(R.string.host_accessibility_guide_title))
                .setMessage(guide)
                .setNeutralButton(
                        activity.getString(R.string.host_open_app_details),
                        (d, w) -> {
                            try {
                                Intent info = new Intent(
                                        Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                                        Uri.fromParts("package", activity.getPackageName(), null));
                                activity.startActivity(info);
                            } catch (Exception ignored) {
                            }
                        })
                .setPositiveButton(activity.getString(R.string.host_got_it), null)
                .show();
    }
}
