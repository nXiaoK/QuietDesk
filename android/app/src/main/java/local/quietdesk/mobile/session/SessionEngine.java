package local.quietdesk.mobile.session;

import android.app.AlertDialog;
import android.content.Context;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.text.InputType;
import android.view.SurfaceHolder;
import android.view.View;
import android.view.WindowManager;
import android.widget.EditText;
import java.io.File;
import local.quietdesk.mobile.DiagnosticReport;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.MobileStrings;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.account.AccountAddress;
import local.quietdesk.mobile.account.AccountManager;
import local.quietdesk.mobile.account.LoginScope;
import local.quietdesk.mobile.core.NativeBridge;
import local.quietdesk.mobile.storage.RelayNodeStore;
import local.quietdesk.mobile.storage.SecureCredentialStore;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/** Owns viewer and approval handles, decoder start, polling and network handoffs. */
final class SessionEngine {
    private final SessionActivity host;
    private final SessionState peer;
    final SessionBookmark bookmark;
    String accountSecret;
    AlertDialog accountPINDialog;
    volatile long sessionHandle;
    boolean started;
    private Thread decoderProbe;
    private Runnable pendingNativeStart;
    private long approvalHandle;
    private String approvalComparisonCode;
    private boolean comparisonConfirmed;
    private SecureCredentialStore.ApprovedConnection pendingApprovedConnection;
    VideoSurfaceDecoder decoder;
    DiagnosticReport diagnosticReport;
    private ConnectivityManager.NetworkCallback networkCallback;
    private String activeNetworkKey = "";
    private boolean polling;
    private AccountManager relaySessionAccount;
    private LoginScope relayLogin;
    private RelayNodeStore.Resolved relayCredentials;
    private boolean relayRevoked;
    private final AccountManager.Listener relayMembership;
    private final Runnable localRelayChanged;
    private RelayNodeStore.Resolved localRelay;
    private final Runnable pollTask;
    private final Runnable approvalPollTask;

    SessionEngine(SessionActivity host) {
        this.host = host;
        bookmark = new SessionBookmark(host);
        this.peer = host.peer;
        relayMembership = (state, failure) -> {
            if (relayCredentials == null || relayRevoked) return;
            if (relayLogin.equals(LoginScope.from(state)) && relayCredentials.sameAccountCredentials(
                    peer.store.relays.resolve(peer.record.relayEndpoint, relayCredentials.node.accountRelayID))) return;
            revokeRelay(R.string.account_relay_unavailable);
        };
        localRelayChanged = () -> host.uiHandler.post(() -> {
            if (localRelay == null || relayRevoked) return;
            var next = peer.store.relays.resolve(localRelay.node.endpoint, "");
            if (next == null || !localRelay.accessKey.equals(next.accessKey)
                    || !localRelay.node.pinnedCertBase64.equals(next.node.pinnedCertBase64)
                    || !localRelay.node.fingerprint.equals(next.node.fingerprint)) {
                revokeRelay(R.string.relay_replaced);
            }
        });
        pollTask = new Runnable() {
            @Override
            public void run() {
                if (!polling || sessionHandle == 0 || host.isFinishing()) {
                    return;
                }
                host.events.receive(NativeBridge.viewerPollEvents(sessionHandle, 32));
                host.files.screenshot.scopeChanged();
                host.uiHandler.postDelayed(this, 16);
            }
        };
        approvalPollTask = new Runnable() {
            @Override
            public void run() {
                if (approvalHandle == 0 || host.isFinishing()) return;
                if (pollApproval()) host.uiHandler.postDelayed(this, 150);
            }
        };
    }

    private JSONObject viewerConfig() throws JSONException {
        JSONObject cfg = new JSONObject();
        cfg.put("host", peer.record.address);
        cfg.put("port", peer.record.port);
        cfg.put("allowUdp", !peer.record.tcpOnly);
        cfg.put("applicationOnly", peer.applicationOnly);
        JSONObject accountDevice = peer.accountViewer ? AccountManager.get(host).state().optJSONObject("device") : null;
        cfg.put("deviceId", accountDevice != null ? accountDevice.optString("uuid") : peer.store.viewerDeviceId());
        cfg.put("deviceName", accountDevice != null ? accountDevice.optString("name") : peer.store.viewerDeviceName());

        if (!peer.accountViewer && peer.record.relayStrategy != null && !"direct".equals(peer.record.relayStrategy)) {
            cfg.put("relayStrategy", peer.record.relayStrategy);
            cfg.put("relayEndpoint", peer.record.relayEndpoint);
            cfg.put("relayDeviceId", peer.record.relayDeviceId);
            if (relayRevoked) throw new IllegalArgumentException(host.getString(R.string.account_relay_unavailable));
            String required = relayCredentials == null ? peer.record.accountRelayID : relayCredentials.node.accountRelayID;
            RelayNodeStore.Resolved relay = peer.store.relays.resolve(peer.record.relayEndpoint, required);
            if (relay == null && required.isEmpty() && "automatic".equals(peer.record.relayStrategy)) {
                cfg.put("relayStrategy", "direct");
                cfg.remove("relayEndpoint");
                cfg.remove("relayDeviceId");
            } else if (relay == null && required.isEmpty()) {
                throw new IllegalArgumentException(host.getString(R.string.relay_replaced));
            } else if (relay == null) {
                throw new IllegalArgumentException(host.getString(R.string.account_relay_unavailable));
            }
            if (relay != null) {
                if (!relay.node.accountRelayID.isEmpty()) bindRelay(relay);
                else {
                    localRelay = relay;
                    peer.store.relays.addListener(localRelayChanged);
                }
                relay.addViewerCredentials(cfg);
            }
        }
        return cfg;
    }

    void startApproval() {
        try {
            approvalHandle = NativeBridge.approvalStart(viewerConfig().toString());
            if (approvalHandle == 0) {
                diagnosticReport.end(true);
                host.scene.showOverlay(host.getString(R.string.approval_unavailable), host.getString(R.string.approval_route_hint), null, null, host.getString(R.string.return_action));
                return;
            }
            approvalComparisonCode = null;
            comparisonConfirmed = false;
            pendingApprovedConnection = null;
            host.scene.showOverlay(host.getString(R.string.approval_wait), host.getString(R.string.approval_sending), null, null, host.getString(R.string.cancel_connect));
            host.uiHandler.post(approvalPollTask);
        } catch (IllegalArgumentException e) {
            diagnosticReport.end(true);
            host.scene.showOverlay(host.getString(R.string.relay_unavailable), e.getMessage(), null, null, host.getString(R.string.return_action));
        } catch (JSONException e) {
            diagnosticReport.end(true);
            host.scene.showOverlay(host.getString(R.string.approval_unavailable), host.getString(R.string.connection_config_invalid), null, null, host.getString(R.string.return_action));
        }
    }

    private boolean pollApproval() {
        try {
            JSONObject status = new JSONObject(NativeBridge.approvalStatus(approvalHandle));
            switch (status.getString("state")) {
                case "waiting":
                    return true;
                case "comparison":
                    String code = status.getString("comparison");
                    if (!code.equals(approvalComparisonCode)) {
                        approvalComparisonCode = code;
                        showApprovalComparison();
                    }
                    return true;
                case "approved":
                    approvalComparisonCode = status.getString("comparison");
                    pendingApprovedConnection = new SecureCredentialStore.ApprovedConnection(
                            status.getString("id"), status.getString("code"));
                    stopApproval();
                    if (comparisonConfirmed) finishApprovedConnection();
                    else showApprovalComparison();
                    return false;
                default:
                    String reason = connectionReason(status, R.string.approval_incomplete);
                    stopApproval();
                    diagnosticReport.end(true);
                    host.scene.showOverlay(host.getString(R.string.approval_missing), reason, host.getString(R.string.approval_retry), this::startApproval, host.getString(R.string.return_action));
                    return false;
            }
        } catch (JSONException e) {
            stopApproval();
            diagnosticReport.end(true);
            host.scene.showOverlay(host.getString(R.string.approval_missing), host.getString(R.string.approval_status_failed), host.getString(R.string.approval_retry), this::startApproval, host.getString(R.string.return_action));
            return false;
        }
    }

    void requestAccountPIN(String request, boolean invalid) {
        if (accountPINDialog != null) accountPINDialog.dismiss();
        MobileUi ui = new MobileUi(host);
        EditText input = ui.input(host.getString(R.string.unattended_pin_hint), "",
                InputType.TYPE_CLASS_NUMBER | InputType.TYPE_NUMBER_VARIATION_PASSWORD);
        input.setFilters(new android.text.InputFilter[]{new android.text.InputFilter.LengthFilter(6)});
        input.setSaveEnabled(false);
        input.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);

        AlertDialog dialog = ui.alert()
                .setTitle(R.string.unattended_pin_title)
                .setMessage(invalid ? host.getString(R.string.unattended_pin_invalid) : null)
                .setView(input)
                .setPositiveButton(R.string.connect, null)
                .setNegativeButton(R.string.cancel_connect, (d, which) -> host.finish())
                .setOnCancelListener(d -> host.finish())
                .create();
        accountPINDialog = dialog;
        dialog.setOnDismissListener(d -> {
            input.getText().clear();
            if (accountPINDialog == dialog) accountPINDialog = null;
        });
        dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        dialog.setOnShowListener(d -> dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
            String pin = input.getText().toString();
            if (!pin.matches("[0-9]{6}")) {
                input.setError(host.getString(R.string.unattended_pin_hint));
                return;
            }
            try {
                sendCommandJson(new JSONObject().put("op", "accountPin").put("request", request).put("pin", pin).toString());
            } catch (JSONException ignored) { }
            dialog.dismiss();
        }));
        dialog.show();
    }

    String connectionReason(JSONObject event, int fallback) {
        return switch (event.optString("reasonCode")) {
            case "denied" -> host.getString(R.string.connection_denied);
            case "bad_secret" -> host.getString(R.string.bad_secret);
            default -> {
                // Legacy peers supplied a fixed Chinese reason without a code.
                String reason = event.optString("reason");
                if (reason.isEmpty()) yield host.getString(fallback);
                if (reason.equals(MobileStrings.legacyChinese(R.string.host_ended))) yield host.getString(R.string.host_ended);
                if (reason.equals(MobileStrings.legacyChinese(R.string.view_revoked))) yield host.getString(R.string.view_revoked);
                yield reason;
            }
        };
    }

    private void showApprovalComparison() {
        host.scene.showOverlay(comparisonConfirmed ? host.getString(R.string.approval_wait) : host.getString(R.string.approval_confirm),
                host.getString(R.string.comparison_help, approvalComparisonCode),
                comparisonConfirmed ? null : host.getString(R.string.approval_code_match),
                comparisonConfirmed ? null : this::confirmApprovalComparison, host.getString(R.string.cancel_connect));
    }

    private void confirmApprovalComparison() {
        if (host.isFinishing() || approvalComparisonCode == null) return;
        comparisonConfirmed = true;
        if (pendingApprovedConnection != null) finishApprovedConnection();
        else showApprovalComparison();
    }

    private void finishApprovedConnection() {
        SecureCredentialStore.ApprovedConnection approved = pendingApprovedConnection;
        pendingApprovedConnection = null;
        approvalComparisonCode = null;
        if (peer.record.id.isEmpty()) {
            bookmark.nearby(approved);
            startNativeSession(approved.code, approved.id);
            return;
        }
        try {
            peer.store.secrets.saveApprovedConnection(peer.record.id, approved);
        } catch (Exception e) {
            host.scene.showOverlay(host.getString(R.string.approval_save_failed), host.getString(R.string.approval_storage_hint), host.getString(R.string.approval_retry), this::startApproval, host.getString(R.string.return_action));
            return;
        }
        host.scene.showOverlay(host.getString(R.string.connect_secure), host.getString(R.string.approval_saved), null, null, host.getString(R.string.cancel_connect));
        startNativeSession(approved.code, approved.id);
    }

    void stopApproval() {
        if (approvalHandle == 0) return;
        NativeBridge.approvalStop(approvalHandle);
        approvalHandle = 0;
    }

    void startDecoderIfReady(SurfaceHolder holder) {
        if (!peer.connected || sessionHandle == 0 || decoder != null || !holder.getSurface().isValid()) return;
        decoder = new VideoSurfaceDecoder(host.getSystemService(android.os.PowerManager.class),
                sessionHandle, holder.getSurface(), peer.videoWidth, peer.videoHeight, null);
        decoder.setPresentationListener((owner, frame) -> {
            if (decoder != owner || !peer.connected || host.isFinishing() || host.isDestroyed()) return;
            host.tools.collaboration.presented(frame);
            if (peer.pictureReady || frame == null || frame.width() <= 0 || frame.height() <= 0) return;
            peer.pictureReady = true;
            host.panel.refreshOperationsPage(true);
            diagnosticReport.frame(frame.width(), frame.height(), owner.currentCodec());
            host.scene.connectionProgress.setVisibility(View.GONE);
            host.scene.updateSessionChrome();
            host.input.touchController.updateCursorVisibility();
            host.tools.refreshVoicePermissions();
            host.files.openRequestedFiles();
            if (!peer.viewOnly) host.access.offerSavedUnlock();
        });
        decoder.start();
    }

    void startNativeSession(String pairingCode, String approvedID) {
        if (decoderProbe != null) decoderProbe.interrupt();
        pendingNativeStart = null;
        Context context = host.getApplicationContext();
        decoderProbe = new Thread(() -> {
            Thread probe = Thread.currentThread();
            var decoders = ViewerVideoCapabilities.detectDecoders(context);
            host.runOnUiThread(() -> {
                if (decoderProbe != probe || host.isFinishing() || host.isDestroyed()) return;
                decoderProbe = null;
                pendingNativeStart = () -> openNativeSession(pairingCode, approvedID, decoders);
                startWhenVisible();
            });
        }, "quietdesk-video-capabilities");
        decoderProbe.start();
    }

    void startWhenVisible() {
        if (!started || pendingNativeStart == null || host.isFinishing()) return;
        Runnable open = pendingNativeStart;
        pendingNativeStart = null;
        open.run();
    }

    private void openNativeSession(String pairingCode, String approvedID, org.json.JSONArray decoders) {
        try {
            peer.appliedLongestEdge = peer.record.longestEdge;
            peer.appliedFps = peer.record.framesPerSecond;
            peer.appliedMbps = peer.record.megabits;

            File clipStorage = new File(host.getFilesDir(), "session_clipboard");
            if (!clipStorage.exists()) {
                clipStorage.mkdirs();
            }

            JSONObject cfg = viewerConfig();
            cfg.put("code", pairingCode);
            cfg.put("approvedId", approvedID);
            if (peer.accountViewer) {
                cfg.put("accountSecret", accountSecret);
                accountSecret = null;
                JSONObject accountState = AccountManager.get(host).state();
                bookmark.signedIn(accountState);
                JSONObject owner = accountState.optJSONObject("account");
                if (owner != null && !peer.record.id.isEmpty()) {
                    cfg.put("accountApproved", peer.store.secrets.loadIDApproval(peer.record.id, AccountAddress.deviceId(peer.record.address), owner.optString("id")));
                }
            }
            cfg.put("longestEdge", peer.record.longestEdge);
            cfg.put("framesPerSecond", peer.record.framesPerSecond);
            cfg.put("megabits", peer.record.megabits);
            cfg.put("autoReconnect", true);
            JSONObject videoCapabilities = new JSONObject().put("decoders", decoders);
            android.view.Display display = host.scene.surfaceView.getDisplay();
            if (display != null) videoCapabilities.put("displayRefreshHz", Math.round(display.getRefreshRate()));
            cfg.put("videoCapabilities", videoCapabilities);
            cfg.put("storageDir", clipStorage.getAbsolutePath());
            cfg.put("collaboration", true);
            cfg.put("remoteApplications", true);
            cfg.put("collaborationMic", host.getPackageManager().hasSystemFeature(android.content.pm.PackageManager.FEATURE_MICROPHONE));

            sessionHandle = NativeBridge.viewerStart(cfg.toString());
            if (sessionHandle == 0) {
                diagnosticReport.end(true);
                host.scene.showOverlay(host.getString(R.string.session_start_failed), peer.accountViewer ? host.getString(R.string.account_connect_failed) : host.getString(R.string.connect_config_hint), null, null, host.getString(R.string.return_action));
                return;
            }
            startDecoderIfReady(host.scene.surfaceView.getHolder());
            registerNetworkHandoffMonitor();
            polling = true;
            host.uiHandler.post(pollTask);
        } catch (Exception e) {
            diagnosticReport.end(true);
            host.scene.showOverlay(host.getString(R.string.start_error), e.getMessage(), null, null, host.getString(R.string.return_action));
        }
    }

    private void registerNetworkHandoffMonitor() {
        ConnectivityManager cm = (ConnectivityManager) host.getSystemService(Context.CONNECTIVITY_SERVICE);
        if (cm == null || networkCallback != null) {
            return;
        }
        networkCallback = new ConnectivityManager.NetworkCallback() {
            @Override
            public void onAvailable(Network network) {
                if (networkCallback != this) return;
                String nextKey = network.toString();
                if (!activeNetworkKey.isEmpty() && !activeNetworkKey.equals(nextKey) && sessionHandle != 0) {
                    host.uiHandler.post(() -> sendCommandJson("{\"op\":\"networkChanged\"}"));
                }
                activeNetworkKey = nextKey;
            }

            @Override public void onCapabilitiesChanged(Network network, NetworkCapabilities caps) {
                if (networkCallback != this || !activeNetworkKey.equals(network.toString())) return;
                boolean next = caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)
                        && !caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
                        && !caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
                        && !caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN);
                if (host.scene.cellularPath != next) {
                    host.scene.cellularPath = next;
                    host.scene.updateNotices();
                }
            }

            @Override public void onLost(Network network) {
                if (networkCallback != this || !activeNetworkKey.equals(network.toString())) return;
                host.scene.cellularPath = false;
                host.scene.updateNotices();
            }
        };
        try {
            cm.registerDefaultNetworkCallback(networkCallback, host.uiHandler);
        } catch (Exception ignored) {
            networkCallback = null;
        }
    }

    void unregisterNetworkHandoffMonitor() {
        ConnectivityManager cm = (ConnectivityManager) host.getSystemService(Context.CONNECTIVITY_SERVICE);
        if (cm != null && networkCallback != null) {
            try {
                cm.unregisterNetworkCallback(networkCallback);
            } catch (Exception ignored) {
            }
            networkCallback = null;
        }
    }

    boolean selectCodec(SessionCodecs menu, String id) {
        if (!peer.connected || !peer.allows("view") || menu != peer.codecs || !menu.selectable(id)) return false;
        try {
            return sendCommandJson(new JSONObject().put("op", "selectCodec").put("codec", id).toString());
        } catch (JSONException ignored) { return false; }
    }

    void sendQuality(long edge, long fps, long mbps) {
        sendQuality(edge, fps, mbps, null);
    }

    void sendQuality(long edge, long fps, long mbps, String presetId) {
        if (!peer.connected || !peer.supportsLiveSettings || !peer.allows("view")) return;
        try {
            JSONObject cmd = new JSONObject();
            cmd.put("op", "quality");
            cmd.put("longestEdge", edge);
            cmd.put("framesPerSecond", fps);
            cmd.put("megabits", mbps);
            cmd.put("presetId", presetId);
            sendCommandJson(cmd.toString());
        } catch (JSONException ignored) {}
    }

    void selectDisplay(long id) {
        if (host.tools.remoteApps.scoped()) return;
        host.files.screenshot.invalidate();
        host.tools.collaboration.pendingDisplay(true);
        try {
            JSONObject cmd = new JSONObject();
            cmd.put("op", "selectDisplay");
            cmd.put("displayId", id);
            sendCommandJson(cmd.toString());
        } catch (JSONException ignored) {}
    }

    boolean relayCommand(String scope, Object command) {
        if (!peer.connected || !peer.accountViewer) return false;
        try {
            return sendCommandJson(new JSONObject().put("op", "relayMenu").put("scope", scope).put("command", command).toString());
        } catch (JSONException invalid) { return false; }
    }

    boolean sendCommandJson(String json) {
        long handle = sessionHandle;
        return handle != 0 && NativeBridge.viewerCommand(handle, json) == 0;
    }

    byte[] cursorImage(long seq) {
        return sessionHandle != 0 ? NativeBridge.viewerGetCursorPng(sessionHandle, seq) : null;
    }

    byte[] clipboardImage() {
        return sessionHandle != 0 ? NativeBridge.viewerPopReceivedPng(sessionHandle) : null;
    }

    void stopDecoder() {
        if (host.tools.collaboration != null) host.tools.collaboration.presented(null);
        if (decoder != null) {
            decoder.stop();
            decoder = null;
        }
    }

    void connect(String pairingCode) {
        if (peer.accountViewer || !peer.record.requestApproval) {
            startNativeSession(pairingCode, null);
        } else {
            SecureCredentialStore.ApprovedConnection approved = peer.record.id.isEmpty() ? null : peer.store.secrets.loadApprovedConnection(peer.record.id);
            if (approved != null) {
                startNativeSession(approved.code, approved.id);
            } else {
                startApproval();
            }
        }
    }

    // A paired connection can first resolve the account relay only after the
    // asynchronous decoder probe. Observe that exact login and credential now.
    private void bindRelay(RelayNodeStore.Resolved relay) {
        AccountManager account = AccountManager.get(host);
        LoginScope login = LoginScope.from(account.state());
        if (login == null || relayCredentials != null &&
                (!login.equals(relayLogin) || !relayCredentials.sameAccountCredentials(relay))) {
            throw new IllegalArgumentException(host.getString(R.string.account_relay_unavailable));
        }
        if (relaySessionAccount == null) {
            relaySessionAccount = account;
            relayLogin = login;
            relayCredentials = relay;
            account.addListener(relayMembership);
        }
        if (relayRevoked) throw new IllegalArgumentException(host.getString(R.string.account_relay_unavailable));
    }

    private void revokeRelay(int message) {
        relayRevoked = true;
        if (decoderProbe != null) decoderProbe.interrupt();
        decoderProbe = null;
        pendingNativeStart = null;
        stopTransport();
        releaseRelay();
        host.files.screenshot.invalidate();
        host.scene.clearDisconnectedSessionUi();
        host.scene.showOverlay(host.getString(R.string.relay_unavailable), host.getString(message),
                null, null, host.getString(R.string.return_action));
    }

    private void releaseRelay() {
        if (localRelay != null) peer.store.relays.removeListener(localRelayChanged);
        localRelay = null;
        if (relaySessionAccount != null) relaySessionAccount.removeListener(relayMembership);
        relaySessionAccount = null;
        relayCredentials = null;
        relayLogin = null;
    }

    void close() {
        bookmark.close();
        if (accountPINDialog != null) accountPINDialog.dismiss();
        if (decoderProbe != null) decoderProbe.interrupt();
        decoderProbe = null;
        pendingNativeStart = null;
        releaseRelay();
        host.uiHandler.removeCallbacksAndMessages(null);
        accountSecret = null;
        stopTransport();
    }

    private void stopTransport() {
        polling = false;
        stopApproval();
        unregisterNetworkHandoffMonitor();
        if (host.tools.sessionAudio != null) host.tools.sessionAudio.suspend();
        stopDecoder();
        if (sessionHandle != 0) {
            NativeBridge.viewerStop(sessionHandle);
            sessionHandle = 0;
        }
    }

    void onAccountPIN(JSONObject ev) throws JSONException {
        requestAccountPIN(ev.getString("request"), ev.getBoolean("invalid"));
    }
}
