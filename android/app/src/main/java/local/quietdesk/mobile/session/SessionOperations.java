package local.quietdesk.mobile.session;

import android.os.Build;
import android.text.TextUtils;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.View;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import local.quietdesk.mobile.R;

/** Navigation, commands and presentation of the operations bottom sheet. */
final class SessionOperations {
    private final SessionActivity host;
    private final SessionState peer;
    private final SessionQuality quality;
    final SessionRelays relays;
    boolean operationsVisible;
    boolean operationsClosing;
    private final java.util.EnumMap<OperationsPage, Integer> operationOffsets = new java.util.EnumMap<>(OperationsPage.class);
    private int quickActionColumn;
    private int panelRevision;
    private TextView meter;
    enum OperationsPage {
        ROOT(0, null), DISPLAY(R.string.panel_display, ROOT), RESOLUTION(R.string.panel_resolution, DISPLAY),
        SECURITY(R.string.panel_security, ROOT), SYSTEM(R.string.panel_system, ROOT),
        CONNECTION(R.string.connection_details, ROOT), RELAYS(R.string.op_route_switch, ROOT), GAME(R.string.panel_game, ROOT);

        final int title;
        final OperationsPage parent;
        OperationsPage(int title, OperationsPage parent) {
            this.title = title;
            this.parent = parent;
        }
    }
    OperationsPage operationsPage = OperationsPage.ROOT;
    private ScrollView operationsScroll;
    OperationsSheet operationsPanel;
    private LinearLayout operationsHeader;
    private View operationsDismissLayer;
    private LinearLayout operationsContent;
    private GameTouchKeys.Draft bindings;

    SessionOperations(SessionActivity host) {
        this.host = host;
        this.peer = host.peer;
        quality = new SessionQuality(host);
        relays = new SessionRelays(host);
    }

    void buildOperationsPanel() {
        operationsDismissLayer = new View(host);
        operationsDismissLayer.setBackgroundColor(0x51071022);
        operationsDismissLayer.setOnTouchListener((view, event) -> {
            if (event.getActionMasked() == MotionEvent.ACTION_DOWN && operationsPanel.interactive()) closeOperations();
            return true;
        });
        operationsDismissLayer.setVisibility(View.GONE);
        host.scene.stageLayout.addView(operationsDismissLayer, new FrameLayout.LayoutParams(-1, -1));
        operationsPanel = new OperationsSheet(host);
        View grip = new View(host);
        grip.setBackground(SessionWidgets.shape(host, SessionPalette.sheet(host).detail(), 3));
        FrameLayout handle = new FrameLayout(host);
        handle.setContentDescription(host.getString(R.string.op_hide));
        handle.setOnClickListener(v -> closeOperations());
        handle.setOnTouchListener(new View.OnTouchListener() {
            float down;
            @Override public boolean onTouch(View view, MotionEvent e) {
                switch (e.getActionMasked()) {
                    case MotionEvent.ACTION_DOWN -> down = e.getRawY();
                    case MotionEvent.ACTION_UP -> {
                        float delta = e.getRawY() - down;
                        if (delta > host.dp(26) || Math.abs(delta) < host.dp(8)) view.performClick();
                    }
                }
                return true;
            }
        });
        handle.addView(grip, new FrameLayout.LayoutParams(host.dp(42), host.dp(4), Gravity.CENTER));
        operationsPanel.addView(handle, new LinearLayout.LayoutParams(-1, host.dp(28)));
        operationsHeader = new LinearLayout(host);
        operationsHeader.setGravity(Gravity.CENTER_VERTICAL);
        operationsPanel.addView(operationsHeader, new LinearLayout.LayoutParams(-1, -2));
        operationsContent = SessionWidgets.column(host);
        operationsContent.setPadding(host.dp(14), host.dp(8), host.dp(14), host.dp(16));
        operationsContent.setClipToPadding(false);
        operationsScroll = new ScrollView(host);
        operationsScroll.setFillViewport(true);
        operationsScroll.addView(operationsContent, new ScrollView.LayoutParams(-1, -2));
        operationsPanel.addView(operationsScroll, new LinearLayout.LayoutParams(-1, 0, 1));
        host.scene.stageLayout.addView(operationsPanel);
    }

    void toggleOperations() {
        if (operationsClosing) {
            operationsClosing = false;
            refreshOperationsPage(true);
            operationsPanel.show();
        } else if (operationsVisible) {
            closeOperations();
        } else if (peer.connected) {
            host.input.hideSoftKeyboard();
            host.input.touchController.cancelInteractions();
            host.input.touchController.releasePointerCaptureIfHeld();
            host.tools.collaboration.cancelGesture();
            if (host.input.canInjectControl()) host.engine.sendCommandJson("{\"op\":\"releaseInput\"}");
            operationsVisible = true;
            operationsPage = OperationsPage.ROOT;
            operationOffsets.clear();
            quickActionColumn = 0;
            operationsDismissLayer.setVisibility(View.VISIBLE);
            refreshOperationsPage(false);
            operationsPanel.show();
            host.tools.refreshVoicePermissions();
            host.scene.updateSessionChrome();
        }
    }

    void closeOperations() {
        if (!operationsVisible || operationsClosing) return;
        relays.cancelPending();
        operationsClosing = true;
        // Both the sheet and the outside shield keep consuming touches until the last frame.
        operationsPanel.dismiss(this::finishOperationsClose);
    }

    void finishOperationsClose() {
        if (!operationsVisible) return;
        relays.cancelPending();
        host.scene.clearRotationRequest();
        operationsPanel.hide();
        operationsClosing = false;
        discardBindings();
        operationsVisible = false;
        operationsPage = OperationsPage.ROOT;
        operationsDismissLayer.setVisibility(View.GONE);
        host.scene.panelStatus = null;
        host.tools.refreshVoicePermissions();
        host.scene.updateSessionChrome();
    }

    void openOperationsPage(OperationsPage page) {
        if (operationsPage == OperationsPage.RELAYS && page != operationsPage) relays.cancelPending();
        if (page == OperationsPage.DISPLAY && operationsPage != OperationsPage.RESOLUTION) {
            quality.opened();
        }
        operationOffsets.put(operationsPage, operationsScroll.getScrollY());
        operationsPage = page;
        refreshOperationsPage(false);
    }

    void backOperationsPage() {
        openOperationsPage(operationsPage.parent);
    }

    void refreshOperationsPage(boolean preserveScroll) {
        if (!operationsVisible || operationsClosing) return;
        if (operationsPage == OperationsPage.GAME && !host.input.canInjectControl()) {
            operationsPage = OperationsPage.ROOT;
            preserveScroll = false;
        }
        if (operationsPage != OperationsPage.GAME) discardBindings();
        int revision = ++panelRevision;
        int position = preserveScroll ? operationsScroll.getScrollY() : operationOffsets.getOrDefault(operationsPage, 0);
        meter = null;
        operationsContent.removeAllViews();
        operationsHeader.removeAllViews();
        host.scene.panelStatus = null;
        if (operationsPage == OperationsPage.ROOT) {
            operationsHeader.setVisibility(View.GONE);
            buildOperationsRoot();
        } else {
            operationsHeader.setVisibility(View.VISIBLE);
            TextView back = SessionWidgets.text(host, "‹", 32, colors().label(), false);
            back.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 32);
            back.setGravity(Gravity.CENTER);
            back.setContentDescription(host.getString(R.string.return_action));
            back.setOnClickListener(v -> backOperationsPage());
            operationsHeader.addView(back, new LinearLayout.LayoutParams(host.dp(48), host.dp(48)));
            TextView title = SessionWidgets.text(host, host.getString(operationsPage.title), 18, colors().label(), false);
            title.setGravity(Gravity.CENTER);
            title.setPadding(0, host.dp(6), 0, host.dp(6));
            title.setAccessibilityHeading(true);
            operationsHeader.addView(title, new LinearLayout.LayoutParams(0, -2, 1));
            operationsHeader.addView(new View(host), new LinearLayout.LayoutParams(host.dp(48), host.dp(48)));
            switch (operationsPage) {
                case DISPLAY -> quality.display();
                case RESOLUTION -> quality.resolution();
                case SECURITY -> host.access.buildSecurityPage();
                case SYSTEM -> host.access.buildSystemPage();
                case CONNECTION -> buildConnectionPage();
                case RELAYS -> relays.render();
                case GAME -> buildGamePage();
                default -> {}
            }
        }
        operationsScroll.post(() -> {
            if (revision == panelRevision && operationsVisible) operationsScroll.scrollTo(0, position);
        });
    }

    void addBlock(View view) {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(-1, -2);
        lp.topMargin = host.dp(12);
        operationsContent.addView(view, lp);
    }

    void addSection(String title) {
        addBlock(SessionWidgets.text(host, title, 16, colors().detail(), false));
    }

    private void buildOperationsRoot() {
        LinearLayout identity = new LinearLayout(host);
        identity.setGravity(Gravity.CENTER_VERTICAL);
        identity.addView(SessionWidgets.icon(host, R.drawable.qd_session_monitor, colors().label()),
                new LinearLayout.LayoutParams(host.dp(22), host.dp(22)));
        LinearLayout labels = SessionWidgets.column(host);
        TextView name = SessionWidgets.text(host, peer.currentHostName(), 15, colors().label(), true);
        name.setSingleLine(true);
        name.setEllipsize(TextUtils.TruncateAt.END);
        labels.addView(name);
        host.scene.panelStatus = SessionWidgets.text(host, "", 12, colors().detail(), false);
        host.scene.panelStatus.setMaxLines(4);
        host.scene.panelStatus.setEllipsize(TextUtils.TruncateAt.END);
        labels.addView(host.scene.panelStatus);
        LinearLayout.LayoutParams labelsParams = new LinearLayout.LayoutParams(0, -2, 1);
        labelsParams.leftMargin = host.dp(12);
        identity.addView(labels, labelsParams);
        identity.addView(SessionWidgets.text(host, "›", 24, colors().detail(), false));
        identity.setOnClickListener(v -> openOperationsPage(OperationsPage.CONNECTION));
        identity.setMinimumHeight(host.dp(62));
        identity.setFocusable(true);
        operationsContent.addView(identity, new LinearLayout.LayoutParams(-1, -2));
        host.scene.updatePanelStatus();

        buildQuickCard();
        buildMediaCard();
        buildInputCard();
        buildToolsCard();
    }

    private SessionPalette.Sheet colors() { return SessionPalette.sheet(host); }
    private String t(int id) { return host.getString(id); }

    private LinearLayout group(int title) {
        LinearLayout card = SessionWidgets.card(host);
        card.setTag(title);
        TextView label = SessionWidgets.text(host, t(title), 15, colors().accent(), true);
        label.setAccessibilityHeading(true);
        label.setPadding(host.dp(16), host.dp(13), host.dp(16), host.dp(10));
        card.addView(label);
        addBlock(card);
        return card;
    }

    private void link(LinearLayout card, int icon, int title, String summary, Runnable open) {
        SessionWidgets.addRow(card, SessionWidgets.row(host, icon, t(title), summary, true, open));
    }

    private void buildQuickCard() {
        LinearLayout card = group(R.string.op_quick);
        int revision = panelRevision;
        QuickActionStrip tiles = new QuickActionStrip(host, quickActionColumn, column -> {
            if (revision == panelRevision) quickActionColumn = column;
        });
        tiles.add(t(R.string.panel_rotate), R.drawable.qd_session_rotate, false, host.scene::rotateSession);
        tiles.add(t(R.string.panel_compact), R.drawable.qd_session_window, false, host.scene::watchInWindow);
        tiles.add(t(R.string.panel_fullscreen), R.drawable.qd_session_fullscreen, false, () -> host.scene.setToolsExpanded(false));
        tiles.add(t(R.string.op_exit), R.drawable.qd_session_exit, false, host.access::requestDisconnect);
        var layout = new LinearLayout.LayoutParams(-1, -2);
        layout.setMargins(host.dp(10), 0, host.dp(10), host.dp(10));
        card.addView(tiles, layout);
        if (relays.available()) link(card, R.drawable.qd_session_overview, R.string.op_route_switch, null, relays::open);
        if (peer.hostCanControl) SessionWidgets.addRow(card, SessionWidgets.switchRow(host,
                t(R.string.view_only_label), peer.viewOnly, checked -> {
                    if (checked != peer.viewOnly) host.scene.toggleViewOnly();
                }));
    }

    private void buildMediaCard() {
        LinearLayout card = group(R.string.op_display);
        if (peer.supportsLiveSettings || (!host.tools.remoteApps.scoped() && !peer.remoteDisplays.isEmpty())) {
            String format = peer.pictureReady ? peer.videoWidth + " × " + peer.videoHeight : null;
            link(card, R.drawable.qd_session_monitor, R.string.op_quality, format, () -> openOperationsPage(OperationsPage.DISPLAY));
        }
        if (peer.supportsRemoteAudio) SessionWidgets.addRow(card, SessionWidgets.switchRow(host,
                t(R.string.op_sound), host.tools.sessionAudio.wantsSystem(), enabled -> {
                    if (enabled != host.tools.sessionAudio.wantsSystem()) host.tools.toggleRemoteAudio();
                }));
        if (host.tools.voiceAllowed("talkToViewer")) SessionWidgets.addRow(card, SessionWidgets.switchRow(host,
                t(R.string.op_talk), host.tools.sessionAudio.isListening(), enabled -> {
                    if (enabled != host.tools.sessionAudio.isListening()) host.tools.togglePeerVoice();
                }));
        if (host.input.touchController.getZoomScale() > 1.02f) SessionWidgets.addRow(card,
                SessionWidgets.row(host, R.drawable.qd_session_reset_zoom, t(R.string.reset_zoom), null, false, host.scene::resetStageZoom));
        if (card.getChildCount() == 1) SessionWidgets.addRow(card,
                SessionWidgets.row(host, 0, t(R.string.op_no_display), null, false, null));
    }

    private void buildInputCard() {
        LinearLayout card = group(R.string.op_input);
        if (!host.input.canInjectControl()) {
            SessionWidgets.addRow(card, SessionWidgets.row(host, R.drawable.qd_session_eye, t(R.string.op_no_input), null, false, null));
            return;
        }
        boolean direct = host.input.touchController.getTouchMode() == TouchInputController.MODE_DIRECT_TOUCH;
        LinearLayout virtual = SessionWidgets.switchRow(host, host.getString(R.string.panel_virtual_mouse),
                host.input.showVirtualMouse, checked -> {
                    host.input.showVirtualMouse = checked;
                    if (!checked) { host.input.virtualMouse.cancel(); host.input.expandedVirtualMouse = false; }
                    host.input.updateMouseControls();
                });
        LinearLayout pointer = SessionWidgets.switchRow(host, host.getString(R.string.panel_mouse_buttons),
                host.input.showPointerButtons, checked -> {
                    host.input.showPointerButtons = checked;
                    host.input.updateMouseControls();
                });
        virtual.setVisibility(direct ? View.VISIBLE : View.GONE);
        pointer.setVisibility(direct ? View.GONE : View.VISIBLE);
        TouchModeSelector segments = new TouchModeSelector(host, direct, index -> {
            int mode = index == 0 ? TouchInputController.MODE_DIRECT_TOUCH : TouchInputController.MODE_TRACKPAD;
            host.input.virtualMouse.cancel();
            host.input.expandedVirtualMouse = false;
            host.tools.collaboration.cancelGesture();
            host.input.touchController.setTouchMode(mode);
            virtual.setVisibility(index == 0 ? View.VISIBLE : View.GONE);
            pointer.setVisibility(index == 1 ? View.VISIBLE : View.GONE);
            host.scene.updateSessionChrome();
        });
        LinearLayout.LayoutParams segmentParams = new LinearLayout.LayoutParams(-1, -2);
        segmentParams.setMargins(host.dp(7), host.dp(7), host.dp(7), 0);
        card.addView(segments, segmentParams);
        card.addView(virtual);
        card.addView(pointer);
        link(card, R.drawable.qd_session_keyboard, R.string.op_toggle_keyboard, null, () -> {
            finishOperationsClose();
            host.input.toggleKeyboardPanel();
        });
        if (host.input.canSwitchRemoteInputSource()) SessionWidgets.addRow(card,
                SessionWidgets.row(host, 0, t(R.string.op_source), null, false, host.input::switchRemoteInputSource));
        link(card, R.drawable.qd_session_game, R.string.panel_game, host.gameKeys.gameKeysEnabled ? t(R.string.session_on) : null,
                () -> openOperationsPage(OperationsPage.GAME));
    }

    private void buildToolsCard() {
        LinearLayout card = group(R.string.op_tools);
        if (host.engine.bookmark.available()) SessionWidgets.addRow(card,
                SessionWidgets.row(host, 0, t(R.string.op_save_target), host.engine.bookmark.detail(), false,
                        host.engine.bookmark::save));
        if (host.tools.remoteApplicationsAvailable()) link(card, R.drawable.qd_session_window, R.string.op_apps,
                host.tools.remoteApps.name(), () -> {
                    if (!host.tools.remoteApplicationsAvailable() || host.tools.remoteApps.busy()) return;
                    finishOperationsClose();
                    host.tools.remoteApps.show();
                    host.tools.applicationChanged();
                });
        if (host.tools.collaboration.canDraw()) {
            SessionWidgets.addRow(card, SessionWidgets.switchRow(host, t(R.string.panel_annotate),
                    host.tools.collaboration.isDrawing(), enabled -> {
                        host.tools.collaboration.setDrawing(enabled);
                        host.gameKeys.syncGameKeys();
                        if (enabled) closeOperations(); else refreshOperationsPage(true);
                    }));
            if (host.tools.collaboration.isDrawing()) SessionWidgets.addRow(card, SessionWidgets.row(host,
                    0, t(R.string.panel_clear_ink), null, false, host.tools.collaboration::clearInk));
        }
        if (host.tools.terminal.allowed()) SessionWidgets.addRow(card, SessionWidgets.row(host, 0,
                t(R.string.op_terminal), null, true, host.tools.terminalPanel::show));
        if (peer.screenshotHost()) {
            boolean ready = peer.screenshotAllowed() && peer.pictureReady && peer.mediaCommitted;
            int title = host.files.screenshot.actionTitle(host.engine.sessionHandle);
            var shot = SessionWidgets.row(host, 0, t(title), ready ? null : t(R.string.remote_screenshot_unavailable),
                    ready, ready ? () -> {
                        if (peer.screenshotAllowed()) host.files.screenshot.begin(host.engine.sessionHandle, host.engine.decoder);
                    } : null);
            shot.setTag(R.string.save_remote_screenshot);
            shot.setEnabled(ready);
            SessionWidgets.addRow(card, shot);
        }
        if (peer.supportsRecording && peer.sessionPermissions != null && peer.allows("recording")) {
            boolean active = host.tools.recordingBadge.getVisibility() == View.VISIBLE;
            SessionWidgets.addRow(card, SessionWidgets.row(host, 0, active ? host.getString(R.string.stop_recording) : t(R.string.op_record),
                    active ? null : t(R.string.session_record_format), true, () -> {
                        if (active) host.engine.sendCommandJson("{\"op\":\"stopRecording\"}");
                        else host.tools.showRecordingRequest();
                    }));
        }
        if (peer.supportsChat && peer.sessionPermissions != null) {
            SessionWidgets.addRow(card, SessionWidgets.row(host, 0, t(R.string.op_chat), null, true,
                    () -> host.tools.chat.show(host, peer.allows("chat"), host.tools::sendChatCommand)));
        }
        if (host.files.receivedFiles != null && host.files.exportingFiles == null && !host.files.savingReceivedFiles) {
            SessionWidgets.addRow(card, SessionWidgets.row(host, 0, t(R.string.op_save_files),
                    host.getString(R.string.op_items, host.files.receivedFiles.size()), true, host.files::chooseReceivedFilesDirectory));
        }
        if (peer.supportsClipboardSync) SessionWidgets.addRow(card, SessionWidgets.row(host, 0, t(R.string.op_clip), null, true, host.files::showClipboardAndFilesDialog));
        boolean control = host.input.canInjectControl();
        if (!peer.viewOnly && (peer.supportsSessionEffects || (peer.supportsSessionUnlock && peer.hostCanControl) || control))
            link(card, R.drawable.qd_session_security, R.string.panel_security, null, () -> openOperationsPage(OperationsPage.SECURITY));
        if (!host.tools.remoteApps.scoped() && control && peer.allows("power")
                && (peer.supportsLockScreenAction || peer.supportsRestartSystem || peer.supportsShutDownSystem))
            link(card, R.drawable.qd_session_power, R.string.panel_system, null, () -> openOperationsPage(OperationsPage.SYSTEM));
        if (!host.tools.remoteApps.scoped() && peer.supportsDesktopActions && host.input.canInjectControl()) {
            SessionWidgets.addRow(card, SessionWidgets.row(host, 0, t(R.string.op_spaces), null, false, null));
            LinearLayout buttons = new LinearLayout(host);
            buttons.setPadding(host.dp(12), 0, host.dp(12), host.dp(12));
            String overview = "windows".equals(peer.hostPlatform) ? t(R.string.op_overview) : t(R.string.op_mission);
            String[] labels = {t(R.string.op_prev), overview, t(R.string.op_next)};
            String[] actions = {"previousSpace", "missionControl", "nextSpace"};
            for (int i = 0; i < labels.length; i++) {
                String action = actions[i];
                TextView button = SessionWidgets.text(host, labels[i], 15, colors().label(), false);
                button.setSingleLine(true);
                button.setGravity(Gravity.CENTER);
                button.setBackground(SessionWidgets.shape(host, colors().track(), 8));
                button.setOnClickListener(v -> host.access.sendDesktopAction(action));
                LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(0, host.dp(44), 1);
                if (i > 0) params.leftMargin = host.dp(8);
                buttons.addView(button, params);
            }
            card.addView(buttons);
        }
        if (card.getChildCount() == 1) SessionWidgets.addRow(card, SessionWidgets.row(host, 0,
                t(R.string.op_no_tools), null, false, null));
    }

    private void discardBindings() {
        if (bindings == null) return;
        bindings = null;
        var keyboard = host.getSystemService(android.view.inputmethod.InputMethodManager.class);
        if (keyboard != null) keyboard.hideSoftInputFromWindow(operationsPanel.getWindowToken(), 0);
    }

    private void buildGamePage() {
        if (bindings == null) bindings = new GameTouchKeys.Draft(host.gameKeys.gameProfile());
        GameTouchKeys.Draft draft = bindings;
        LinearLayout mode = SessionWidgets.card(host);
        addBlock(mode);
        Runnable refresh = () -> {
            mode.removeAllViews();
            mode.addView(SessionWidgets.switchRow(host, t(R.string.panel_game),
                    draft.modified() ? t(R.string.keys_save_first) : null, host.gameKeys.gameKeysEnabled, !draft.modified(), enabled -> {
                        if (draft != bindings || !host.input.canInjectControl()) return;
                        host.gameKeys.gameKeysEnabled = enabled;
                        host.engine.sendCommandJson("{\"op\":\"releaseInput\"}");
                        host.input.clearAllStickyModifiers();
                        if (enabled) {
                            host.tools.collaboration.setDrawing(false);
                            closeOperations();
                        }
                        host.gameKeys.syncGameKeys();
                    }));
        };
        addBlock(new GameKeyPicker(host, draft, refresh, () -> {
            if (draft != bindings || operationsClosing) return;
            boolean saved = host.gameKeys.saveGameProfile(draft);
            android.widget.Toast.makeText(host, saved ? R.string.keys_saved : R.string.keys_save_failed,
                    android.widget.Toast.LENGTH_SHORT).show();
            if (saved) {
                discardBindings();
                refreshOperationsPage(true);
            }
        }));
    }

    private void connectionDetail(LinearLayout card, int label, String value) {
        SessionWidgets.addRow(card, SessionWidgets.row(host, 0, host.getString(label), value, false, null));
    }

    void updateMeter() {
        if (meter == null || !operationsVisible || operationsPage != OperationsPage.CONNECTION) return;
        meter.setVisibility(peer.meter == null ? View.GONE : View.VISIBLE);
        meter.setText(peer.meter == null ? "" : peer.meter.detail(host));
    }

    private void buildConnectionPage() {
        LinearLayout card = SessionWidgets.card(host);
        connectionDetail(card, R.string.session_device, peer.currentHostName());
        if (peer.supportsSystemSummary && peer.sessionPermissions != null) {
            boolean allowed = peer.allows("systemSummary");
            SessionWidgets.addRow(card, SessionWidgets.row(host, 0, host.getString(R.string.session_system_summary),
                    allowed ? null : host.getString(R.string.session_awaiting_permission),
                    allowed, allowed ? () -> host.engine.sendCommandJson("{\"op\":\"systemSummary\"}") : null));
        }
        connectionDetail(card, R.string.session_status, host.getString(R.string.session_connected));
        connectionDetail(card, R.string.session_local_model, Build.MODEL + " · Android " + Build.VERSION.RELEASE);
        connectionDetail(card, R.string.session_route, host.scene.liveRouteLabel());
        meter = SessionWidgets.text(host, "", 14, colors().detail(), false);
        meter.setPadding(host.dp(20), 0, host.dp(20), host.dp(14));
        card.addView(meter, new LinearLayout.LayoutParams(-1, -2));
        updateMeter();
        if (relays.available()) link(card, 0, R.string.op_route_switch, null, relays::open);
        if (!host.scene.rttLabel().isEmpty()) connectionDetail(card, R.string.session_rtt, host.scene.rttLabel());
        connectionDetail(card, R.string.session_usage, host.getString(R.string.session_usage_hint));
        String video = peer.videoWidth + " × " + peer.videoHeight;
        if (peer.pictureReady && host.engine.decoder != null && host.engine.decoder.currentCodec() >= 0) video += switch (host.engine.decoder.currentCodec()) { case 2 -> " · AV1"; case 1 -> " · HEVC"; default -> " · H.264"; };
        connectionDetail(card, R.string.session_video_size, video);
        if (peer.mediaCommitted) connectionDetail(card, R.string.session_stream, host.getString(R.string.session_ready));
        if (host.engine.decoder != null) connectionDetail(card, R.string.session_decoder, host.engine.decoder.diagnosticSummary(host));
        connectionDetail(card, R.string.session_input, host.getString(host.input.canInjectControl() ? R.string.session_control_allowed : R.string.view_only_label));
        if (peer.remoteAudioEnabled) connectionDetail(card, R.string.session_audio, host.getString(R.string.session_on));
        addBlock(card);
    }
}
