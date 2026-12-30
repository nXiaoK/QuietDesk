package local.quietdesk.mobile.session;

import android.content.Context;
import android.view.View;
import android.widget.Toast;
import local.quietdesk.mobile.R;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/** Routes ordered native events on the main thread. Only consumes the current viewer handle. */
final class SessionEvents {
    private final SessionActivity host;
    private final SessionState peer;

    SessionEvents(SessionActivity host) {
        this.host = host;
        this.peer = host.peer;
    }

    void receive(String raw) {
        if (raw == null || raw.length() <= 2) {
            return;
        }
        try {
            JSONArray events = new JSONArray(raw);
            for (int i = 0; i < events.length(); i++) {
                JSONObject ev = events.optJSONObject(i);
                if (ev == null) {
                    continue;
                }
                String kind = ev.optString("event", "");
                if (host.isFinishing()) return;
                if (host.access.exitRequested) {
                    // A final lock receipt may still be pending. Never start a new UI flow during this wait.
                    if (host.access.exitLockTimeout == null) return;
                    if ("relaySwitching".equals(kind) || "reconnecting".equals(kind) || "retryConnecting".equals(kind)
                            || "retryDeferred".equals(kind) || "ended".equals(kind)) {
                        host.access.finishWithLockReport(host.getString(R.string.exit_lock_uncertain), false);
                        return;
                    }
                    if (!"desktopAction".equals(kind)) continue;
                }
                dispatch(kind, ev);
            }
        } catch (JSONException | RuntimeException ignored) {
            // A malformed event cannot be treated as an acknowledgement.
        }
    }

    void dispatch(String kind, JSONObject ev) throws JSONException {
        switch (kind) {
            case "pictureBytes" -> onPictureBytes(ev);
            case "sessionCapabilities" -> onSessionCapabilities(ev);
            case "chatPeer", "chatLocal", "chatText" -> host.tools.chat.receive(ev);
            case "recording" -> host.tools.showRecordingState(ev);
            case "systemSummary" -> host.tools.showSystemSummary(ev);
            case "terminalFrame" -> host.tools.terminal.receive(ev);
            case "remoteApplication", "remoteApplicationReady" -> host.tools.remoteApps.receive(ev);
            case "collaborationCapabilities" -> host.tools.onCollaborationCapabilities(ev);
            case "collaborationVoice" -> host.tools.sessionAudio.voiceEpoch(ev.optLong("epoch"));
            case "collaborationCanvas" -> host.tools.collaboration.declare(ev.optJSONObject("state"));
            case "collaborationDraw" -> host.tools.collaboration.drawPeer(ev.optJSONArray("points"));
            case "collaborationClear" -> host.tools.collaboration.clearPeer();
            case "sessionPermissions" -> onSessionPermissions(ev);
            case "connected" -> onConnected(ev);
            case "control" -> onControl(ev);
            case "cursor" -> host.input.onCursor(ev);
            case "inputStatus", "inputActionTimeout" -> host.input.onInputActionTimeout(ev);
            case "typeTextResult" -> host.input.onTypeTextResult(ev);
            case "stream" -> onStream(ev);
            case "codecs" -> {
                JSONObject menu = ev.optJSONObject("menu");
                if (peer.connected && peer.supportsLiveSettings) {
                    peer.codecs = SessionCodecs.parse(menu);
                    if (peer.codecs != null && menu.optBoolean("declined"))
                        host.scene.showTransientMessage(host.getString(R.string.op_codec_declined), SessionPalette.LABEL, 4000);
                    host.panel.refreshOperationsPage(true);
                }
            }
            case "displays" -> onDisplays(ev);
            case "audio" -> host.tools.onAudio(ev);
            case "sessionEffects" -> host.access.onSessionEffects(ev);
            case "sessionUnlock" -> host.access.onSessionUnlock(ev);
            case "desktopAction" -> host.access.onDesktopAction(ev);
            case "clipboardManifest" -> host.files.onClipboardManifest(ev);
            case "clipboardText" -> host.files.onClipboardText(ev);
            case "clipboardPng" -> host.files.onClipboardPng(ev);
            case "fileOffer" -> host.files.showIncomingFileOfferDialog(ev);
            case "filesReceived" -> host.files.onFilesReceived(ev);
            case "mediaCommitted" -> onMediaCommitted(ev);
            case "accountPIN" -> host.engine.onAccountPIN(ev);
            case "relayUsage" -> {
                if (peer.accountViewer && peer.connected) {
                    peer.meter = SessionMeter.parse(ev.optJSONObject("usage"));
                    host.scene.updatePanelStatus();
                    host.panel.updateMeter();
                }
            }
            case "relayMenu" -> host.panel.relays.receive(ev.optJSONObject("menu"));
            case "relaySwitching" -> {
                host.engine.diagnosticReport.reconnecting();
                host.scene.clearDisconnectedSessionUi();
                host.scene.showOverlay(host.getString(R.string.op_route_changing),
                        ev.optBoolean("fallback") ? host.getString(R.string.op_route_fallback) : peer.record.endpointLabel(),
                        null, null, host.getString(R.string.cancel_connect));
            }
            case "relayBudgetWarning" -> host.scene.showTransientMessage(host.getString(R.string.op_route_last), SessionPalette.LABEL, 8000);
            case "accountRoute" -> onAccountRoute(ev);
            case "legacyVideo" -> onLegacyVideo(ev);
            case "mediaPath" -> onMediaPath(ev);
            case "accountWaiting" -> host.scene.showOverlay(host.getString(R.string.id_wait), host.getString(R.string.id_verify), null, null, host.getString(R.string.cancel_connect));
            case "accountApprovalSaved" -> host.engine.bookmark.approved(ev);
            case "relayPath" -> onRelayPath(ev);
            case "rtt" -> onRtt(ev);
            case "reconnecting" -> onReconnecting(ev);
            case "retryConnecting" -> onRetryConnecting(ev);
            case "retryDeferred" -> onRetryDeferred(ev);
            case "ended" -> onEnded(ev);
            default -> { }
        }
    }

    private void onPictureBytes(JSONObject ev) {
        peer.receivedPictureBytes = Math.max(peer.receivedPictureBytes, ev.optLong("bytes"));
        host.scene.updatePanelStatus();
    }

    private void onSessionCapabilities(JSONObject ev) {
        peer.supportsSystemSummary = ev.optBoolean("systemSummary");
        peer.supportsChat = ev.optBoolean("chat");
        peer.supportsRecording = ev.optBoolean("recording");
    }

    private void onSessionPermissions(JSONObject ev) {
        peer.sessionPermissions = ev.isNull("sessionID") ? null : ev;
        host.files.permissionChanged();
        if (!peer.screenshotAllowed()) host.files.screenshot.invalidate();
        host.tools.remoteApps.permissionChanged(peer.sessionPermissions != null && peer.allows("view"));
        if (!host.tools.terminal.allowed()) host.tools.terminalPanel.close();
        host.tools.collaboration.permissions(peer.sessionPermissions);
        host.tools.showRequiredApplicationPicker();
        host.tools.sessionAudio.stopTalking();
        host.tools.refreshVoicePermissions();
        host.tools.chat.permission(peer.sessionPermissions != null && peer.allows("chat"));
        if (peer.sessionPermissions == null || !peer.allows("systemSummary")) host.tools.closeSystemSummary();
        if (!host.input.canInjectControl()) {
            host.input.touchController.cancelInteractions();
            host.input.clearAllStickyModifiers();
            host.input.hideSoftKeyboard();
        }
        host.scene.updateSessionChrome();
        host.panel.refreshOperationsPage(true);
    }

    private void onConnected(JSONObject ev) {
        if (peer.applicationOnly && !ev.optBoolean("applicationOnly")) {
            Toast.makeText(host, R.string.remote_apps_only_required, Toast.LENGTH_LONG).show();
            host.finish();
            return;
        }
        peer.applicationOnly = ev.optBoolean("applicationOnly");
        host.tools.terminalPanel.close();
        peer.collaborationCapabilities = null;
        peer.sessionPermissions = null;
        host.tools.refreshVoicePermissions();
        peer.supportsSystemSummary = false;
        peer.supportsChat = false;
        peer.supportsRecording = false;
        host.tools.chat.reset();
        host.tools.closeSystemSummary();
        peer.connected(ev);
        host.files.transfers.connected(ev);
        host.engine.diagnosticReport.connected(peer.hostCanControl, peer.supportsLiveSettings, peer.supportsRemoteAudio);
        host.input.refreshModifierPills();
        peer.appliedLongestEdge = ev.optLong("longestEdge", peer.appliedLongestEdge);
        peer.appliedFps = ev.optLong("framesPerSecond", peer.appliedFps);
        peer.appliedMbps = ev.optLong("megabits", peer.appliedMbps);
        String remoteName = ev.optString("name", "");
        String remoteId = ev.isNull("deviceId") ? "" : ev.optString("deviceId", "");
        host.engine.bookmark.connected(remoteId);
        host.tools.remoteApps.identify(remoteId, peer.applicationOnly);
        host.tools.applicationFocusLost = false;
        host.scene.applicationCover.setVisibility(View.GONE);
        peer.videoWidth = Math.max(2, ev.optInt("width", peer.videoWidth));
        peer.videoHeight = Math.max(2, ev.optInt("height", peer.videoHeight));
        host.scene.cursorView.setRemoteDimensions(peer.videoWidth, peer.videoHeight);
        host.input.touchController.updateCursorVisibility();
        if (host.engine.decoder != null) {
            host.engine.decoder.updateDimensions(peer.videoWidth, peer.videoHeight);
        }
        if (!remoteName.isEmpty()) {
            peer.hostName = remoteName;
        }
        host.scene.updateSessionChrome();
        if (!peer.accountViewer && !peer.record.id.isEmpty()) {
            if (peer.usingNearbyAddress && peer.record.remoteDeviceId.equalsIgnoreCase(remoteId)) {
                peer.store.updateEndpoint(peer.record.id, remoteId, peer.record.address, peer.record.port);
            }
            if (!peer.usingNearbyAddress || peer.record.remoteDeviceId.equalsIgnoreCase(remoteId)) {
                peer.store.updateConfirmedHost(peer.record.id, remoteName, remoteId);
            }
        }
        int rememberedEffects = host.access.effectsMemory == null ? 0 : host.access.effectsMemory.connectionState();
        if (!peer.viewOnly && peer.supportsSessionEffects && rememberedEffects != 0) {
            boolean muted = (rememberedEffects & SessionEffectsMemory.MUTED) != 0;
            boolean privacy = (rememberedEffects & SessionEffectsMemory.PRIVACY) != 0;
            boolean lock = (rememberedEffects & SessionEffectsMemory.LOCK) != 0 && peer.supportsSessionLock;
            boolean dim = (rememberedEffects & SessionEffectsMemory.DIM) != 0 && peer.supportsDisplayDimming && peer.builtInDisplayDimmable;
            if (muted || privacy || lock || dim) {
                host.access.postEffects(muted, privacy, lock, dim);
            }
        }
        host.scene.applyAspectFitLayout();
        host.scene.updatePanelStatus();
        host.panel.refreshOperationsPage(true);
        host.scene.centerOverlay.setVisibility(View.GONE);
        if (!peer.pictureReady) host.scene.connectionProgress.show(peer.applicationOnly ? R.string.remote_apps_loading : R.string.wait_picture);
        host.engine.startDecoderIfReady(host.scene.surfaceView.getHolder());
        if (host.access.deviceMemoryKey != null && host.getSharedPreferences("quietdesk_session_effects", Context.MODE_PRIVATE)
                .getBoolean("lock_unconfirmed_" + host.access.deviceMemoryKey, false)) {
            host.access.setLockUnconfirmed(false);
            host.scene.showTransientMessage(peer.remoteScreenLocked ? host.getString(R.string.session_lock_verified)
                    : host.getString(R.string.session_lock_not_verified), SessionPalette.LABEL, 6000);
        }
    }

    private void onControl(JSONObject ev) {
        if (!ev.optBoolean("canControl")) host.tools.collaboration.cancelGesture();
        if (peer.hostCanControl && !ev.optBoolean("canControl", false)) {
            host.input.touchController.cancelInteractions();
        }
        peer.hostCanControl = ev.optBoolean("canControl", false);
        host.tools.remoteApps.permissionChanged(peer.sessionPermissions != null && peer.allows("view"));
        if (!host.tools.terminal.allowed()) host.tools.terminalPanel.close();
        host.input.touchController.updateCursorVisibility();
        if (!host.input.canInjectControl()) {
            host.input.clearAllStickyModifiers();
            host.input.hideSoftKeyboard();
        }
        host.scene.updateSessionChrome();
        host.scene.updatePanelStatus();
        host.panel.refreshOperationsPage(true);
    }

    private void onStream(JSONObject ev) {
        peer.videoWidth = Math.max(2, ev.optInt("width", peer.videoWidth));
        peer.videoHeight = Math.max(2, ev.optInt("height", peer.videoHeight));
        peer.appliedLongestEdge = ev.optLong("longestEdge", peer.appliedLongestEdge);
        peer.appliedFps = ev.optLong("framesPerSecond", peer.appliedFps);
        peer.appliedMbps = ev.optLong("megabits", peer.appliedMbps);
        host.scene.cursorView.setRemoteDimensions(peer.videoWidth, peer.videoHeight);
        if (host.engine.decoder != null) {
            host.engine.decoder.updateDimensions(peer.videoWidth, peer.videoHeight);
        }
        String err = ev.isNull("error") ? null : ev.optString("error", null);
        if (err != null && !err.isEmpty()) {
            Toast.makeText(host, host.getString(R.string.session_quality_error, err), Toast.LENGTH_SHORT).show();
        }
        host.scene.applyAspectFitLayout();
        host.scene.updatePanelStatus();
        host.panel.refreshOperationsPage(true);
    }

    private void onDisplays(JSONObject ev) {
        host.tools.collaboration.pendingDisplay(!ev.isNull("pending"));
        peer.remoteDisplays.clear();
        JSONArray arr = ev.optJSONArray("displays");
        if (arr != null) {
            for (int d = 0; d < arr.length(); d++) {
                JSONObject obj = arr.optJSONObject(d);
                if (obj != null) {
                    peer.remoteDisplays.add(new SessionState.DisplayItem(
                            obj.optLong("id", 0L),
                            obj.optString("name", host.getString(R.string.session_display_default)),
                            obj.optInt("width", 0),
                            obj.optInt("height", 0),
                            obj.optBoolean("isMain", false)));
                }
            }
        }
        if (!ev.isNull("selected")) {
            peer.selectedDisplayId = ev.optLong("selected", peer.selectedDisplayId);
        }
        String err = ev.isNull("error") ? null : ev.optString("error", null);
        if (err != null && !err.isEmpty()) {
            Toast.makeText(host, host.getString(R.string.session_display_error, err), Toast.LENGTH_SHORT).show();
        }
        host.panel.refreshOperationsPage(true);
    }

    private void onMediaCommitted(JSONObject ev) {
        if (!peer.mediaCommitted) {
            peer.mediaCommitted = true;
            host.panel.refreshOperationsPage(true);
        }
        host.scene.updatePanelStatus();
    }

    private void onAccountRoute(JSONObject ev) {
        host.engine.bookmark.route();
        peer.mediaRoute.account(ev.optString("controlRoute"), ev.optString("label"));
        host.engine.diagnosticReport.selection(host, ev.optString("selection", ""));
        host.scene.updateSessionChrome();
        host.scene.routeChanged();
    }

    private void onLegacyVideo(JSONObject ev) {
        peer.mediaRoute.legacyFrame();
        host.scene.routeChanged();
    }

    private void onMediaPath(JSONObject ev) throws JSONException {
        JSONObject entry = ev.optJSONObject("observation");
        if (entry == null) return;
        if (peer.mediaRoute.observe(entry.optInt("phase"), entry.optInt("path"))) host.scene.routeChanged();
        host.engine.diagnosticReport.mediaPath(entry);
    }

    private void onRelayPath(JSONObject ev) throws JSONException {
        String state = ev.optString("state", "");
        JSONObject entry = ev.optJSONObject("observation");
        if (entry == null) {
            peer.mediaRoute.manual(state);
        } else {
            peer.mediaRoute.peer(state);
            host.engine.diagnosticReport.peer(entry);
        }
        host.scene.routeChanged();
    }

    private void onRtt(JSONObject ev) {
        peer.latestRttMs = ev.optDouble("milliseconds", -1);
        host.engine.diagnosticReport.roundTrip(peer.latestRttMs);
        host.scene.updatePanelStatus();
    }

    private void onReconnecting(JSONObject ev) {
        host.engine.diagnosticReport.reconnecting();
        host.scene.clearDisconnectedSessionUi();
        int attempt = ev.optInt("attempt", 1);
        int secs = Math.max(1, (int) Math.ceil(ev.optDouble("delaySeconds", 1.0)));
        String reason = ev.optString("reason", host.getString(R.string.session_interrupted));
        String message = host.getString(R.string.session_retry_delay, reason, secs, attempt);
        host.scene.showOverlay(host.getString(R.string.reconnecting), message, host.getString(R.string.retry_now),
                () -> host.engine.sendCommandJson("{\"op\":\"retryNow\"}"), host.getString(R.string.return_action));
    }

    private void onRetryConnecting(JSONObject ev) {
        int attempt = ev.optInt("attempt", 1);
        host.scene.showOverlay(host.getString(R.string.retry_attempt), host.getString(R.string.session_retry_endpoint, attempt, peer.record.endpointLabel()),
                null, null, host.getString(R.string.cancel_connect));
    }

    private void onRetryDeferred(JSONObject ev) {
        host.engine.diagnosticReport.reconnecting();
        host.scene.clearDisconnectedSessionUi();
        host.scene.showOverlay(host.getString(R.string.reconnect_wait), ev.optString("reason", ""),
                host.getString(R.string.retry_now), () -> host.engine.sendCommandJson("{\"op\":\"retryNow\"}"), host.getString(R.string.return_action));
    }

    private void onEnded(JSONObject ev) {
        host.engine.diagnosticReport.end(!ev.optBoolean("localStop") && !ev.optBoolean("hostEnded"));
        if (peer.connected && peer.supportsSessionLock && peer.effectLockOnDisconnect && !ev.optBoolean("localStop")) {
            Toast.makeText(host, R.string.session_lock_interrupted, Toast.LENGTH_LONG).show();
        }
        host.scene.clearDisconnectedSessionUi();
        boolean canRetry = ev.optBoolean("retryable", false)
                && !ev.optBoolean("localStop", false) && !ev.optBoolean("hostEnded", false);
        String reason = host.engine.connectionReason(ev, R.string.session_ended);
        host.scene.showOverlay(canRetry ? host.getString(R.string.connect_failed) : host.getString(R.string.session_ended), reason,
                canRetry ? host.getString(R.string.retry_connect) : null, canRetry ? host::recreate : null, host.getString(R.string.return_action));
    }
}
