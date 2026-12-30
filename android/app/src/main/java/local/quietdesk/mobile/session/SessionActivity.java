package local.quietdesk.mobile.session;

import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.content.res.Configuration;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.KeyEvent;
import android.view.WindowManager;
import android.widget.Toast;
import java.io.File;
import local.quietdesk.mobile.AppLanguage;
import local.quietdesk.mobile.ConnectionMode;
import local.quietdesk.mobile.DiagnosticReport;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.account.AccountAddress;
import local.quietdesk.mobile.account.AccountManager;
import local.quietdesk.mobile.account.DeviceRoute;
import local.quietdesk.mobile.storage.DeviceRecord;
import local.quietdesk.mobile.storage.DeviceRecordStore;
import org.json.JSONException;

/** The Android lifecycle and composition root for one remote desktop session. */
public final class SessionActivity extends Activity {
    final Handler uiHandler = new Handler(Looper.getMainLooper());
    final SessionState peer = new SessionState(this);
    final SessionEngine engine = new SessionEngine(this);
    final SessionEvents events = new SessionEvents(this);
    final SessionInput input = new SessionInput(this);
    final SessionGameKeys gameKeys = new SessionGameKeys(this);
    final SessionFiles files = new SessionFiles(this);
    final SessionSecurity access = new SessionSecurity(this);
    final SessionTools tools = new SessionTools(this);
    final SessionOperations panel = new SessionOperations(this);
    final SessionChrome scene = new SessionChrome(this);

    public static final String EXTRA_ACCOUNT_NID = "account_nid";
    public static final String EXTRA_ACCOUNT_NAME = "account_name";
    private static final String EXTRA_ACCOUNT_LAUNCH = "account_launch";
    private record IDLaunch(String token, String secret) {}
    private static final java.util.concurrent.atomic.AtomicReference<IDLaunch> idLaunch = new java.util.concurrent.atomic.AtomicReference<>();
    public static final String EXTRA_RECORD_ID = "record_id";
    public static final String EXTRA_APPLICATION_ONLY = "application_only";
    private static volatile int activeSessionCount = 0;
    private static volatile long lastSessionEndedElapsedMs = 0L;

    public static void launchDevice(Activity activity, DeviceRoute route, String name, String recordId, boolean viewOnly, boolean applicationOnly) {
        activity.startActivity(route.put(new Intent(activity, SessionActivity.class))
                .putExtra(EXTRA_ACCOUNT_NID, route.nid()).putExtra(EXTRA_ACCOUNT_NAME, name)
                .putExtra(EXTRA_RECORD_ID, recordId).putExtra("viewOnly", viewOnly)
                .putExtra(EXTRA_APPLICATION_ONLY, applicationOnly));
        activity.overridePendingTransition(R.anim.qd_sheet_in, R.anim.qd_route_hold);
    }

    public static void launchAccount(Activity activity, int nid, String name, String recordId, String secret, ConnectionMode mode) {
        Intent intent = mode.apply(new Intent(activity, SessionActivity.class))
                .putExtra(EXTRA_ACCOUNT_NID, nid).putExtra(EXTRA_ACCOUNT_NAME, name).putExtra(EXTRA_RECORD_ID, recordId);
        if (secret != null) {
            String token = java.util.UUID.randomUUID().toString();
            idLaunch.set(new IDLaunch(token, secret));
            intent.putExtra(EXTRA_ACCOUNT_LAUNCH, token);
            new Handler(Looper.getMainLooper()).postDelayed(() -> {
                IDLaunch pending = idLaunch.get();
                if (pending != null && token.equals(pending.token())) idLaunch.compareAndSet(pending, null);
            }, 30_000);
        }
        activity.startActivity(intent);
        activity.overridePendingTransition(R.anim.qd_sheet_in, R.anim.qd_route_hold);
    }

    public static boolean isAnySessionActive() {
        return activeSessionCount > 0;
    }

    public static long lastSessionEndedElapsedMs() {
        return lastSessionEndedElapsedMs;
    }

    @Override
    protected void attachBaseContext(Context base) {
        super.attachBaseContext(AppLanguage.wrapViewer(base));
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        if (SystemPicture.occupied()) {
            Toast.makeText(this, R.string.session_pip_busy, Toast.LENGTH_SHORT).show();
            finish();
            return;
        }
        if (savedInstanceState != null) {
            files.receivedFiles = savedInstanceState.getStringArrayList("receivedFiles");
            files.exportingFiles = savedInstanceState.getStringArrayList("exportingFiles");
        }
        File directory = new File(getFilesDir(), "session_clipboard/recordings");
        File[] existingRecordings = directory.listFiles((parent, name) -> name.endsWith(".mp4"));
        if (existingRecordings != null) {
            for (File file : existingRecordings) files.addExportPath(file.getAbsolutePath());
        }
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);

        peer.store = new DeviceRecordStore(this);
        files.showFilesAfterConnect = savedInstanceState == null && getIntent().getBooleanExtra("openFiles", false);
        int nid = getIntent().getIntExtra(EXTRA_ACCOUNT_NID, 0);
        peer.applicationOnly = getIntent().getBooleanExtra(EXTRA_APPLICATION_ONLY, false)
                || (savedInstanceState != null && savedInstanceState.getBoolean(EXTRA_APPLICATION_ONLY));
        peer.viewOnly = (savedInstanceState == null ? getIntent().getBooleanExtra("viewOnly", false)
                : savedInstanceState.getBoolean("viewOnly", getIntent().getBooleanExtra("viewOnly", false)));
        if (getIntent().hasExtra("directory.uuid")) {
            DeviceRoute route = DeviceRoute.read(getIntent());
            if (route.nid() != nid || !DeviceRoute.available(route.resolve(AccountManager.get(this).state()))) {
                Toast.makeText(this, R.string.session_device_changed, Toast.LENGTH_SHORT).show();
                finish();
                return;
            }
        }
        peer.accountViewer = nid >= 100000000 && nid <= 999999999;
        IDLaunch launch = idLaunch.get();
        if (peer.accountViewer && launch != null && launch.token().equals(getIntent().getStringExtra(EXTRA_ACCOUNT_LAUNCH))
                && idLaunch.compareAndSet(launch, null)) engine.accountSecret = launch.secret();
        peer.record = peer.store.findById(getIntent().getStringExtra(EXTRA_RECORD_ID));
        if (!peer.accountViewer && getIntent().hasExtra("nearby.host")) {
            Intent source = getIntent();
            String address = source.getStringExtra("nearby.host");
            int port = source.getIntExtra("nearby.port", 0);
            String device = source.getStringExtra("nearby.id");
            if (address == null || address.isEmpty() || port < 1 || port > 65535 || device == null) {
                finish();
                return;
            }
            if (peer.record == null && !source.hasExtra(EXTRA_RECORD_ID)) {
                peer.record = new DeviceRecord("", source.getStringExtra("nearby.name"), address, port, device,
                        false, 1920, 60, 12, "", "direct", "", "", 0);
                peer.record.requestApproval = true;
            } else if (DeviceRecordStore.acceptsNearbyAddress(peer.record, device)) {
                // Only commit the new address after the peer authenticates.
                peer.usingNearbyAddress = true;
                try { peer.record = DeviceRecord.fromJson(peer.record.toJson()); }
                catch (JSONException malformed) { finish(); return; }
                peer.record.address = address;
                peer.record.port = port;
            } else {
                finish();
                return;
            }
        }
        if (peer.accountViewer && (peer.record == null || AccountAddress.deviceId(peer.record.address) != nid)) {
            peer.record = new DeviceRecord("", getIntent().getStringExtra(EXTRA_ACCOUNT_NAME), "qd:" + nid, 5908, "",
                    false, 1920, 60, 12, "", "direct", "", "", 0);
        }
        if (peer.record != null) {
            access.deviceMemoryKey = peer.record.id.isEmpty() ? peer.record.address : peer.record.id;
            access.effectsMemory = new SessionEffectsMemory(this, access.deviceMemoryKey);
        }
        String pairingCode = peer.accountViewer || peer.record == null || peer.record.requestApproval ? null : peer.store.secrets.loadPairingCode(peer.record.id);
        if (peer.record == null || (!peer.accountViewer && !peer.record.requestApproval && pairingCode == null)) {
            finish();
            return;
        }

        engine.diagnosticReport = DiagnosticReport.begin();
        activeSessionCount++;
        scene.buildUi();
        scene.enterImmersiveFullscreen();
        engine.connect(pairingCode);
    }

    @Override
    public void onConfigurationChanged(Configuration configuration) {
        super.onConfigurationChanged(configuration);
        tools.remoteApps.resize();
        if (scene.sessionRow != null) {
            input.discardImeText();
            gameKeys.clearGameKeys();
            tools.collaboration.cancelGesture();
            tools.sessionAudio.stopTalking();
            input.touchController.cancelInteractions();
            input.virtualMouse.cancel();
            input.pointerControls.cancel();
            if (input.canInjectControl()) engine.sendCommandJson("{\"op\":\"releaseInput\"}");
            input.touchController.releasePointerCaptureIfHeld();
            scene.applySessionOrientation(configuration);
            if (scene.rotationTarget != Configuration.ORIENTATION_UNDEFINED && configuration.orientation == scene.rotationTarget) {
                panel.finishOperationsClose();
            } else {
                panel.refreshOperationsPage(true);
            }
            input.buildComputerKeys(input.functionPage);
            if (input.expandedVirtualMouse) input.virtualMouse.post(scene::updateStageProjection);
            if (!isInPictureInPictureMode()) scene.enterImmersiveFullscreen();
        }
    }

    @Override
    public void onBackPressed() {
        handleSessionBack();
    }

    void handleSessionBack() {
        if (access.exitRequested || isFinishing() || panel.operationsClosing) return;
        if (scene.localWindow()) {
            scene.restoreDesktop();
        } else if (input.keyboardPanelVisible) {
            input.hideSoftKeyboard();
            scene.updateSessionChrome();
        } else if (panel.operationsVisible && panel.operationsPage != SessionOperations.OperationsPage.ROOT) {
            panel.backOperationsPage();
        } else if (panel.operationsVisible) {
            panel.closeOperations();
        } else if (peer.connected && peer.pictureReady) {
            access.requestDisconnect();
        } else finish();
    }

    @Override
    protected void onStart() {
        super.onStart();
        engine.started = true;
        scene.updateNotices();
        tools.refreshVoicePermissions();
        engine.startWhenVisible();
        tools.showRequiredApplicationPicker();
        if (engine.sessionHandle != 0 && !tools.remoteApps.needsSelection()) {
            engine.sendCommandJson("{\"op\":\"idle\",\"idle\":false}");
            engine.sendCommandJson("{\"op\":\"pause\",\"paused\":false}");
        }
    }

    @Override
    protected void onSaveInstanceState(Bundle state) {
        super.onSaveInstanceState(state);
        state.putBoolean("viewOnly", peer.viewOnly);
        state.putBoolean(EXTRA_APPLICATION_ONLY, peer.applicationOnly);
        state.putStringArrayList("receivedFiles", files.receivedFiles);
        state.putStringArrayList("exportingFiles", files.exportingFiles);
    }

    @Override
    public void onWindowFocusChanged(boolean focused) {
        super.onWindowFocusChanged(focused);
        files.screenshot.foreground(focused && files.resumed);
        if (focused) files.openRequestedFiles();
        if (!focused) {
            input.discardImeText();
            engine.sendCommandJson("{\"op\":\"releaseInput\"}");
            if (input.virtualMouse != null) {
                input.virtualMouse.cancel();
                input.clearAllStickyModifiers();
            }
        }
        gameKeys.syncGameKeys();
        if (!focused && tools.collaboration != null) {
            gameKeys.clearGameKeys();
            tools.collaboration.cancelGesture();
            tools.sessionAudio.stopTalking();
            input.touchController.cancelInteractions();
            input.touchController.releasePointerCaptureIfHeld();
        }
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (scene.systemPicture != null) scene.systemPicture.resume();
        files.resumed = true;
        files.screenshot.foreground(hasWindowFocus());
        files.openRequestedFiles();
    }

    @Override public void onPictureInPictureModeChanged(boolean enabled, Configuration configuration) {
        super.onPictureInPictureModeChanged(enabled, configuration);
        if (scene.systemPicture != null) scene.systemPicture.modeChanged(enabled);
    }

    @Override
    protected void onUserLeaveHint() {
        files.screenshot.invalidate();
        if (scene.systemPicture != null && scene.sessionWindow != null && scene.sessionWindow.small()) scene.systemPicture.leaving();
        super.onUserLeaveHint();
    }

    @Override
    protected void onPause() {
        panel.relays.cancelPending();
        files.pauseConfirmations();
        tools.terminalPanel.close();
        files.resumed = false;
        files.screenshot.foreground(false);
        if (tools.collaboration == null) { super.onPause(); return; }
        input.discardImeText();
        gameKeys.clearGameKeys();
        tools.collaboration.cancelGesture();
        tools.sessionAudio.suspend();
        peer.remoteAudioEnabled = false;
        super.onPause();
    }

    @Override
    protected void onStop() {
        if (scene.systemPicture != null && scene.systemPicture.active() && !isChangingConfigurations()) finish();
        if (tools.collaboration == null) { super.onStop(); return; }
        tools.collaboration.cancelGesture();
        engine.started = false;
        scene.updateNotices();
        tools.refreshVoicePermissions();
        if (engine.sessionHandle != 0) engine.sendCommandJson("{\"op\":\"stopRecording\"}");
        tools.chat.close();
        tools.remoteApps.hide();
        tools.closeSystemSummary();
        if (input.touchController != null) {
            input.touchController.cancelInteractions();
            input.touchController.releasePointerCaptureIfHeld();
            input.clearAllStickyModifiers();
        }
        if (engine.sessionHandle != 0 && !isFinishing() && !tools.remoteApps.needsSelection()) {
            engine.sendCommandJson("{\"op\":\"releaseInput\"}");
            engine.sendCommandJson("{\"op\":\"pause\",\"paused\":true}");
            engine.sendCommandJson("{\"op\":\"idle\",\"idle\":true}");
        }
        super.onStop();
    }

    @Override
    protected void onDestroy() {
        if (access.disconnectDialog != null) access.disconnectDialog.dismiss();
        tools.remoteApps.reset();
        tools.terminalPanel.close();
        if (scene.systemPicture != null) scene.systemPicture.close();
        files.resetTransfers();
        files.screenshot.invalidate();
        if (scene.surfaceView != null) unregisterReceiver(files.screenshotScreenOff);
        engine.close();
        if (engine.diagnosticReport != null) {
            activeSessionCount--;
            lastSessionEndedElapsedMs = android.os.SystemClock.elapsedRealtime();
            engine.diagnosticReport.end(false);
        }
        super.onDestroy();
    }

    int dp(float value) { return SessionWidgets.dp(this, value); }

    @Override public boolean dispatchKeyEvent(KeyEvent event) {
        return (input.touchController != null && input.handleHardwareKey(event)) || super.dispatchKeyEvent(event);
    }

    @Override protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        files.result(requestCode, resultCode, data);
    }
}
