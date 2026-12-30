package local.quietdesk.mobile.session;

import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.ActivityInfo;
import android.content.res.ColorStateList;
import android.content.res.Configuration;
import android.graphics.Insets;
import android.graphics.drawable.InsetDrawable;
import android.graphics.drawable.RippleDrawable;
import android.os.Build;
import android.text.TextUtils;
import android.util.TypedValue;
import android.view.DisplayCutout;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.view.WindowInsets;
import android.view.WindowInsetsController;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import java.util.Locale;
import local.quietdesk.mobile.R;

/** Video stage, connection overlay, orientation, window controls and session notices. */
final class SessionChrome {
    private final SessionActivity host;
    private final SessionState peer;
    FrameLayout stageLayout;
    private FrameLayout zoomContainer;
    SurfaceView surfaceView;
    CursorOverlayView cursorView;
    TextView panelStatus;
    LinearLayout sessionRow;
    SessionWindow sessionWindow;
    SystemPicture systemPicture;
    private LinearLayout bottomToolbar;
    private LinearLayout dockTools;
    private FrameLayout dockBox;
    private Button zoomReset;
    private ImageView restoreToolsBtn;
    private LinearLayout operationsBtn;
    private LinearLayout keyboardBtn;
    private LinearLayout overviewBtn;
    private LinearLayout showDesktopBtn;
    private SessionNotices notices;
    boolean cellularPath;
    android.widget.ScrollView centerOverlay;
    ConnectionProgressView connectionProgress;
    private TextView overlayTitle;
    private TextView overlayMessage;
    private Button retryButton;
    private Button returnButton;
    private Runnable retryAction;
    TextView applicationCover;
    long lastCursorImageSeq = -1;
    boolean hudExpanded = true;
    int rotationTarget = Configuration.ORIENTATION_UNDEFINED;
    private int previousOrientationRequest;
    private final Runnable rotationTimeout;

    SessionChrome(SessionActivity host) {
        this.host = host;
        this.peer = host.peer;
        rotationTimeout = () -> {
            if (rotationTarget == Configuration.ORIENTATION_UNDEFINED || host.isFinishing()) return;
            clearRotationRequest();
            try {
                if (host.getRequestedOrientation() != previousOrientationRequest) host.setRequestedOrientation(previousOrientationRequest);
            } catch (IllegalStateException | SecurityException ignored) {}
            showTransientMessage(host.getString(R.string.panel_rotation_unavailable), SessionPalette.LABEL, 2500);
        };
    }

    void buildUi() {
        stageLayout = new FrameLayout(host) {
            @Override
            protected void onSizeChanged(int w, int h, int oldw, int oldh) {
                super.onSizeChanged(w, h, oldw, oldh);
                post(SessionChrome.this::applyAspectFitLayout);
            }

            @Override
            public boolean onTouchEvent(MotionEvent event) {
                if (!peer.pictureReady || localWindow() || host.panel.operationsVisible) return true;
                return (host.tools.collaboration != null && host.tools.collaboration.touch(event))
                        || (host.input.touchController != null && host.input.touchController.onTouchEvent(event));
            }

            @Override
            protected boolean dispatchHoverEvent(MotionEvent event) {
                if (host.tools.collaboration != null) host.tools.collaboration.penLeft(event);
                return super.dispatchHoverEvent(event);
            }

            @Override
            public boolean onGenericMotionEvent(MotionEvent event) {
                if (!peer.pictureReady || localWindow() || host.panel.operationsVisible) return true;
                return (host.input.touchController != null && host.input.touchController.onGenericMotionEvent(event))
                        || super.onGenericMotionEvent(event);
            }
        };
        stageLayout.setMotionEventSplittingEnabled(true);
        stageLayout.setBackgroundColor(SessionPalette.BG);
        stageLayout.setFocusable(true);
        stageLayout.setFocusableInTouchMode(true);

        zoomContainer = new FrameLayout(host);
        // Let the cursor extend into the letterbox when its hotspot is on the last pixel.
        zoomContainer.setClipChildren(false);
        stageLayout.addView(zoomContainer, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT));

        surfaceView = new SurfaceView(host);
        zoomContainer.addView(surfaceView, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT, Gravity.CENTER));

        cursorView = new CursorOverlayView(host);
        cursorView.addOnLayoutChangeListener((view, left, top, right, bottom,
                oldLeft, oldTop, oldRight, oldBottom) -> updateStageProjection());
        zoomContainer.addView(cursorView, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT, Gravity.CENTER));

        host.input.touchController = new TouchInputController(host, stageLayout, zoomContainer, cursorView, host.input);

        InputPreferences.read(host).apply(host.input);
        host.tools.collaboration = new CollaborationSurface(host, host.input.touchController, host.input::canInjectControl, host.engine::sendCommandJson);
        zoomContainer.addView(host.tools.collaboration, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT, Gravity.CENTER));

        surfaceView.getHolder().addCallback(new SurfaceHolder.Callback() {
            @Override
            public void surfaceCreated(SurfaceHolder holder) {
                host.engine.startDecoderIfReady(holder);
            }

            @Override
            public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {}

            @Override
            public void surfaceDestroyed(SurfaceHolder holder) {
                host.engine.stopDecoder();
            }
        });

        host.input.setupHiddenImeField();
        host.registerReceiver(host.files.screenshotScreenOff, new IntentFilter(Intent.ACTION_SCREEN_OFF));
        buildCenterOverlay();
        host.input.buildMouseControls();
        host.tools.buildVoiceControl();

        LinearLayout root = new LinearLayout(host);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(SessionPalette.BG);
        sessionRow = new LinearLayout(host);
        sessionWindow = new SessionWindow(host, sessionRow, this::restoreDesktop, host.access::requestDisconnect, () -> {
            updateSessionChrome();
            host.tools.refreshVoicePermissions();
            host.input.touchController.updateCursorVisibility();
        });
        root.addView(sessionWindow, new LinearLayout.LayoutParams(-1, 0, 1f));
        systemPicture = new SystemPicture(host, new SystemPicture.Viewer() {
            @Override public boolean available() { return peer.connected && peer.pictureReady && !host.isFinishing() && !host.isDestroyed(); }
            @Override public void showVideoOnly(boolean enabled) {
                sessionWindow.showSmall(!enabled, false);
                host.tools.refreshVoicePermissions();
            }
            @Override public int videoWidth() { return peer.videoWidth; }
            @Override public int videoHeight() { return peer.videoHeight; }
        });
        if (systemPicture.supported()) sessionWindow.enablePicture(systemPicture::explain);
        sessionRow.addView(stageLayout);
        buildBottomToolbar(sessionRow);
        host.panel.buildOperationsPanel();
        buildTransientMessage();
        host.input.buildKeyboardPanel(root);
        host.gameKeys.buildGameKeys();
        applySessionOrientation(host.getResources().getConfiguration());
        configureSessionInsets(root);

        host.setContentView(root);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            host.getOnBackInvokedDispatcher().registerOnBackInvokedCallback(
                    android.window.OnBackInvokedDispatcher.PRIORITY_DEFAULT, host::handleSessionBack);
        }
        updateSessionChrome();
    }

    private void configureSessionInsets(LinearLayout root) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            host.getWindow().setDecorFitsSystemWindows(false);
        }
        root.setOnApplyWindowInsetsListener((view, insets) -> {
            DisplayCutout cutout = insets.getDisplayCutout();
            int top = cutout == null ? 0 : cutout.getSafeInsetTop();
            int left = cutout == null ? 0 : cutout.getSafeInsetLeft();
            int right = cutout == null ? 0 : cutout.getSafeInsetRight();
            int bottom = cutout == null ? 0 : cutout.getSafeInsetBottom();
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                boolean visible = insets.isVisible(WindowInsets.Type.ime());
                if (host.input.keyboardVisible != visible) {
                    host.input.keyboardVisible = visible;
                    if (!visible) {
                        host.input.keyboardRequested = false;
                        if (!host.input.computerKeyboardSelected) {
                            host.input.keyboardPanelVisible = false;
                            host.input.discardImeText();
                            if (host.input.hiddenImeInput.hasFocus()) stageLayout.requestFocus();
                        }
                    }
                    updateSessionChrome();
                }
                Insets ime = insets.getInsets(WindowInsets.Type.ime());
                bottom = Math.max(bottom, ime.bottom);
            }
            Insets gestures = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R
                    ? insets.getInsetsIgnoringVisibility(WindowInsets.Type.systemGestures())
                    : insets.getSystemGestureInsets();
            host.input.touchController.setSystemGestures(gestures);
            // Keep bottom controls above the home gesture without shrinking the landscape video.
            int home = gestures.left > 0 || gestures.right > 0 ? Math.max(0, gestures.bottom - bottom) : 0;
            boolean portrait = host.getResources().getConfiguration().orientation == Configuration.ORIENTATION_PORTRAIT;
            dockBox.setPadding(0, 0, 0, portrait ? home : 0);
            host.input.keyboardPanel.setPadding(0, 0, 0, home);
            view.setPadding(left, top, right, bottom);
            return insets;
        });
    }

    private void buildBottomToolbar(LinearLayout parent) {
        bottomToolbar = new LinearLayout(host);
        bottomToolbar.setOrientation(LinearLayout.VERTICAL);
        bottomToolbar.setBackgroundColor(SessionPalette.BG);

        dockTools = new LinearLayout(host);
        dockTools.setGravity(Gravity.CENTER);
        overviewBtn = dockButton(host.getString(R.string.toolbar_windows), R.drawable.qd_session_overview, v -> host.access.sendDesktopAction("missionControl"));
        showDesktopBtn = dockButton(host.getString(R.string.toolbar_desktop), R.drawable.qd_session_desktop, v -> host.access.sendDesktopAction("showDesktop"));
        keyboardBtn = dockButton(host.getString(R.string.toolbar_keyboard), R.drawable.qd_session_keyboard, v -> host.input.toggleKeyboardPanel());
        operationsBtn = dockButton(host.getString(R.string.toolbar_operations), R.drawable.qd_session_tools, v -> host.panel.toggleOperations());
        bottomToolbar.addView(dockTools);

        dockBox = new FrameLayout(host) {
            @Override
            protected void onMeasure(int widthMeasureSpec, int heightMeasureSpec) {
                int available = View.MeasureSpec.getSize(widthMeasureSpec) - getPaddingLeft() - getPaddingRight();
                boolean landscape = getResources().getConfiguration().orientation == Configuration.ORIENTATION_LANDSCAPE;
                bottomToolbar.getLayoutParams().width = landscape ? available : Math.min(host.dp(560), Math.max(0, available));
                super.onMeasure(widthMeasureSpec, heightMeasureSpec);
            }
        };
        dockBox.addView(bottomToolbar, new FrameLayout.LayoutParams(-1, -1, Gravity.CENTER));
        parent.addView(dockBox);
        dockBox.setVisibility(View.GONE);

        restoreToolsBtn = SessionWidgets.icon(host, R.drawable.qd_session_tools, SessionPalette.LABEL);
        restoreToolsBtn.setContentDescription(host.getString(R.string.session_toolbar_show));
        restoreToolsBtn.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_YES);
        restoreToolsBtn.setBackground(new InsetDrawable(SessionWidgets.shape(host, SessionPalette.LAUNCHER, 20), host.dp(4)));
        restoreToolsBtn.setPadding(host.dp(12), host.dp(12), host.dp(12), host.dp(12));
        restoreToolsBtn.setOnClickListener(v -> setToolsExpanded(true));
        FrameLayout.LayoutParams restoreParams = new FrameLayout.LayoutParams(host.dp(48), host.dp(48), Gravity.BOTTOM | Gravity.END);
        restoreParams.setMargins(host.dp(12), 0, host.dp(12), host.dp(12));
        stageLayout.addView(restoreToolsBtn, restoreParams);
    }

    void applySessionOrientation(Configuration configuration) {
        boolean landscape = configuration.orientation == Configuration.ORIENTATION_LANDSCAPE;
        boolean largeText = configuration.fontScale > 1.3f;
        sessionRow.setOrientation(landscape ? LinearLayout.HORIZONTAL : LinearLayout.VERTICAL);
        stageLayout.setLayoutParams(landscape
                ? new LinearLayout.LayoutParams(0, -1, 1f)
                : new LinearLayout.LayoutParams(-1, 0, 1f));
        dockBox.setLayoutParams(landscape
                ? new LinearLayout.LayoutParams(host.dp(largeText ? 126 : 68), -1)
                : new LinearLayout.LayoutParams(-1, LinearLayout.LayoutParams.WRAP_CONTENT));
        LinearLayout[] orderedTools = landscape
                ? new LinearLayout[] {operationsBtn, keyboardBtn, showDesktopBtn, overviewBtn}
                : new LinearLayout[] {overviewBtn, showDesktopBtn, keyboardBtn, operationsBtn};
        boolean stacked = false;
        int column = host.dp(Math.min(560, configuration.screenWidthDp)) / orderedTools.length;
        for (LinearLayout tool : orderedTools) {
            if (tool.getParent() instanceof LinearLayout row) row.removeView(tool);
            if (!landscape && largeText) {
                TextView label = (TextView) tool.getChildAt(1);
                stacked |= label.getPaint().measureText(label.getText().toString()) + host.dp(8) > column;
            }
        }
        dockTools.removeAllViews();
        dockTools.setMinimumHeight(landscape || stacked ? 0 : host.dp(largeText ? 80 : 54));
        dockTools.setOrientation(landscape || stacked ? LinearLayout.VERTICAL : LinearLayout.HORIZONTAL);
        LinearLayout row = dockTools;
        for (int i = 0; i < orderedTools.length; i++) {
            if (stacked && i % 2 == 0) {
                // The upper row collapses when neither host desktop action is available.
                row = new LinearLayout(host);
                row.setGravity(Gravity.CENTER_VERTICAL);
                dockTools.addView(row, new LinearLayout.LayoutParams(-1, -2));
            }
            LinearLayout tool = orderedTools[i];
            tool.setMinimumHeight(stacked ? host.dp(60) : 0);
            row.addView(tool, landscape
                    ? new LinearLayout.LayoutParams(-1, 0, 1f)
                    : new LinearLayout.LayoutParams(0, stacked ? -2 : -1, 1f));
        }
        dockTools.setLayoutParams(new LinearLayout.LayoutParams(-1, -1));
        if (host.panel.operationsPanel != null) host.panel.operationsPanel.position(landscape);
    }

    void rotateSession() {
        if (rotationTarget != Configuration.ORIENTATION_UNDEFINED || host.isFinishing()) return;
        int orientation = host.getResources().getConfiguration().orientation;
        if (host.isInMultiWindowMode() || orientation == Configuration.ORIENTATION_UNDEFINED) {
            showTransientMessage(host.getString(R.string.panel_rotation_unavailable), SessionPalette.LABEL, 2500);
            return;
        }
        boolean landscape = orientation == Configuration.ORIENTATION_LANDSCAPE;
        rotationTarget = landscape ? Configuration.ORIENTATION_PORTRAIT : Configuration.ORIENTATION_LANDSCAPE;
        previousOrientationRequest = host.getRequestedOrientation();
        // The system can silently ignore an orientation request, especially on large displays.
        host.uiHandler.postDelayed(rotationTimeout, 2000);
        try {
            host.setRequestedOrientation(landscape
                    ? ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT
                    : ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE);
        } catch (IllegalStateException | SecurityException ignored) {
            rotationTimeout.run();
        }
    }

    void clearRotationRequest() {
        host.uiHandler.removeCallbacks(rotationTimeout);
        rotationTarget = Configuration.ORIENTATION_UNDEFINED;
    }

    private void buildTransientMessage() {
        LinearLayout stack = SessionWidgets.column(host);
        FrameLayout.LayoutParams top = new FrameLayout.LayoutParams(-1, -2, Gravity.TOP);
        top.setMargins(host.dp(8), host.dp(8), host.dp(8), 0);
        stageLayout.addView(stack, top);
        host.tools.recordingBadge = SessionWidgets.text(host, "", 14, SessionPalette.LABEL, true);
        host.tools.recordingBadge.setPadding(host.dp(12), host.dp(12), host.dp(12), host.dp(12));
        host.tools.recordingBadge.setBackground(SessionWidgets.shape(host, SessionPalette.TOAST, 10));
        host.tools.recordingBadge.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        host.tools.recordingBadge.setOnClickListener(v -> host.engine.sendCommandJson("{\"op\":\"stopRecording\"}"));
        LinearLayout.LayoutParams badgeParams = new LinearLayout.LayoutParams(-2, -2);
        badgeParams.gravity = Gravity.END;
        stack.addView(host.tools.recordingBadge, badgeParams);
        host.tools.recordingBadge.setVisibility(View.GONE);
        zoomReset = new Button(host);
        zoomReset.setAllCaps(false);
        zoomReset.setSingleLine();
        zoomReset.setTextColor(SessionPalette.LABEL);
        zoomReset.setTextSize(TypedValue.COMPLEX_UNIT_SP, 14);
        zoomReset.setContentDescription(host.getString(R.string.reset_zoom));
        zoomReset.setCompoundDrawablesWithIntrinsicBounds(R.drawable.qd_session_reset_zoom, 0, 0, 0);
        zoomReset.setCompoundDrawablePadding(host.dp(6));
        zoomReset.setPadding(host.dp(12), 0, host.dp(12), 0);
        zoomReset.setMinimumHeight(host.dp(48));
        zoomReset.setMinWidth(0);
        zoomReset.setBackground(new RippleDrawable(ColorStateList.valueOf(0x55FFFFFF),
                SessionWidgets.shape(host, 0xD9111319, 12, 0x55FFFFFF), null));
        zoomReset.setOnClickListener(v -> resetStageZoom());
        zoomReset.setVisibility(View.GONE);
        LinearLayout.LayoutParams zoomParams = new LinearLayout.LayoutParams(-2, -2);
        zoomParams.gravity = Gravity.RIGHT;
        stack.addView(zoomReset, zoomParams);
        zoomReset.addOnLayoutChangeListener((v, l, t, r, b, ol, ot, or, ob) -> positionZoomReset());
        notices = new SessionNotices(host);
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(-2, -2);
        params.gravity = Gravity.CENTER_HORIZONTAL;
        params.topMargin = host.dp(4);
        stack.addView(notices, params);
    }

    void updateNotices() {
        if (notices != null) notices.state(host.engine.started && peer.connected && peer.pictureReady && !localWindow(), host.panel.operationsVisible,
                peer.connected && peer.effectPrivacy, peer.connected && cellularPath);
    }

    void resetStageZoom() {
        host.input.virtualMouse.cancel();
        host.input.pointerControls.cancel();
        host.input.touchController.cancelInteractions();
        host.tools.collaboration.cancelGesture();
        host.input.touchController.resetZoom();
    }

    void updateZoomReset() {
        float scale = host.input.touchController.getZoomScale();
        boolean visible = scale > 1.02f && peer.connected && peer.pictureReady && !localWindow() && hudExpanded
                && !host.panel.operationsVisible && !host.input.keyboardPanelVisible && !host.gameKeys.gameKeysEnabled && !host.tools.collaboration.isDrawing()
                && host.input.draggingLabel.getVisibility() != View.VISIBLE;
        zoomReset.setVisibility(visible ? View.VISIBLE : View.GONE);
        if (!visible) return;
        String label = String.format(Locale.getDefault(), scale < 1.05f ? "%.2f×" : "%.1f×", scale);
        if (!TextUtils.equals(label, zoomReset.getText())) {
            zoomReset.setText(label);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) zoomReset.setStateDescription(label);
        }
        positionZoomReset();
    }

    void positionZoomReset() {
        if (zoomReset == null || zoomReset.getVisibility() != View.VISIBLE) return;
        View stack = (View) zoomReset.getParent();
        float bottom = stack.getY() + zoomReset.getBottom();
        float tipY = host.input.virtualMouse.getY() + host.dp(VirtualMouseGeometry.WHEEL_SPACE - VirtualMouseGeometry.GAP_Y);
        boolean overlap = host.input.virtualMouse.getVisibility() == View.VISIBLE && tipY < bottom + host.dp(8)
                && host.input.virtualMouse.getX() + host.input.virtualMouse.getWidth() > stack.getX() + zoomReset.getLeft() - host.dp(8);
        zoomReset.setTranslationX(overlap ? -zoomReset.getLeft() : 0);
    }

    void showTransientMessage(String text, int color, long duration) {
        if (notices != null) {
            notices.message(text, color, duration);
            notices.bringToFront();
            ((View) notices.getParent()).bringToFront();
        }
    }

    boolean localWindow() {
        return (systemPicture != null && systemPicture.active()) || (sessionWindow != null && sessionWindow.blocksInput());
    }

    void watchInWindow() {
        if (!peer.connected || !peer.pictureReady || localWindow()) return;
        host.tools.terminalPanel.close();
        host.files.screenshot.invalidate();
        host.input.hideSoftKeyboard();
        host.input.discardImeText();
        host.gameKeys.clearGameKeys();
        host.gameKeys.gameKeysEnabled = false;
        host.tools.collaboration.cancelGesture();
        host.tools.sessionAudio.stopTalking();
        host.input.touchController.cancelInteractions();
        host.input.touchController.releasePointerCaptureIfHeld();
        host.input.virtualMouse.cancel();
        host.input.expandedVirtualMouse = false;
        host.input.pointerControls.cancel();
        host.input.clearAllStickyModifiers();
        if (host.input.canInjectControl()) host.engine.sendCommandJson("{\"op\":\"releaseInput\"}");
        host.panel.finishOperationsClose();
        hudExpanded = true;
        updateWindowDescription();
        sessionWindow.showSmall(true, true);
    }

    void updateWindowDescription() {
        String latency = rttLabel();
        sessionWindow.describe(peer.currentHostName(), liveRouteLabel() + (latency.isEmpty() ? "" : " · " + latency),
                peer.videoWidth, peer.videoHeight, peer.effectPrivacy);
    }

    void restoreDesktop() {
        if (!sessionWindow.small()) return;
        // The gesture belongs to the local container until expansion has finished.
        sessionWindow.showSmall(false, peer.connected && peer.pictureReady);
    }

    void setToolsExpanded(boolean expanded) {
        hudExpanded = expanded;
        if (!expanded) {
            host.input.hideSoftKeyboard();
            host.panel.closeOperations();
        }
        updateSessionChrome();
    }

    void updateSessionChrome() {
        updateNotices();
        boolean expanded = hudExpanded || !peer.connected;
        boolean control = host.input.canInjectControl();
        boolean keyboardOpen = expanded && control && host.input.keyboardPanelVisible;
        dockBox.setVisibility(peer.connected && peer.pictureReady && !localWindow() && expanded && !keyboardOpen ? View.VISIBLE : View.GONE);
        restoreToolsBtn.setVisibility(peer.connected && peer.pictureReady && !localWindow() && !expanded ? View.VISIBLE : View.GONE);
        host.input.keyboardPanel.setVisibility(keyboardOpen ? View.VISIBLE : View.GONE);
        host.input.computerKeyScroller.setVisibility(keyboardOpen && host.input.computerKeyboardSelected ? View.VISIBLE : View.GONE);
        host.input.remoteInputSourceButton.setVisibility(keyboardOpen && host.tools.remoteApps.scoped() && host.input.canSwitchRemoteInputSource()
                ? View.VISIBLE : View.GONE);
        host.input.keyboardTabs.select(host.input.computerKeyboardSelected ? 1 : 0);
        host.input.styleKeyboardTab(host.input.inputMethodTab, !host.input.computerKeyboardSelected);
        host.input.styleKeyboardTab(host.input.computerKeyboardTab, host.input.computerKeyboardSelected);
        keyboardBtn.setEnabled(control);
        keyboardBtn.setAlpha(control ? 1 : 0.46f);
        keyboardBtn.setBackground(SessionWidgets.shape(host, keyboardOpen ? SessionPalette.TOOLBAR_ACTIVE : SessionPalette.BG, 6));
        operationsBtn.setBackground(SessionWidgets.shape(host, host.panel.operationsVisible ? SessionPalette.TOOLBAR_ACTIVE : SessionPalette.BG, 6));
        overviewBtn.setVisibility(control && peer.supportsDesktopActions && !host.tools.remoteApps.scoped() ? View.VISIBLE : View.GONE);
        showDesktopBtn.setVisibility(control && peer.supportsShowDesktop ? View.VISIBLE : View.GONE);
        host.input.updateMouseControls();
        updateZoomReset();
        host.gameKeys.syncGameKeys();
    }

    void toggleViewOnly() {
        host.input.touchController.cancelInteractions();
        host.tools.collaboration.cancelGesture();
        peer.viewOnly = !peer.viewOnly;
        if (peer.viewOnly) {
            host.tools.terminalPanel.close();
            host.engine.sendCommandJson("{\"op\":\"releaseInput\"}");
            host.input.clearAllStickyModifiers();
            host.input.hideSoftKeyboard();
        }
        host.input.touchController.updateCursorVisibility();
        updateSessionChrome();
        updatePanelStatus();
        host.panel.refreshOperationsPage(true);
    }

    private LinearLayout dockButton(String label, int icon, View.OnClickListener onClick) {
        LinearLayout item = SessionWidgets.column(host);
        item.setGravity(Gravity.CENTER);
        item.setContentDescription(label);
        item.setOnClickListener(onClick);
        item.setBackground(SessionWidgets.shape(host, SessionPalette.BG, 6));
        item.addView(SessionWidgets.icon(host, icon, SessionPalette.TOOLBAR_ITEM),
                new LinearLayout.LayoutParams(host.dp(20), host.dp(20)));
        TextView text = SessionWidgets.text(host, label, 11, SessionPalette.TOOLBAR_ITEM, false);
        text.setIncludeFontPadding(false);
        text.setGravity(Gravity.CENTER);
        text.setMaxLines(2);
        text.setEllipsize(TextUtils.TruncateAt.END);
        text.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(-1, -2);
        params.topMargin = host.dp(3);
        item.addView(text, params);
        return item;
    }

    Button sessionButton(String label, View.OnClickListener onClick) {
        Button button = new Button(host);
        button.setText(label);
        button.setAllCaps(false);
        button.setLetterSpacing(0);
        button.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13);
        button.setMinimumWidth(host.dp(48));
        button.setMinWidth(host.dp(48));
        button.setMinimumHeight(host.dp(48));
        button.setMinHeight(host.dp(48));
        button.setStateListAnimator(null);
        button.setBackgroundTintList(null);
        button.setPadding(host.dp(10), host.dp(5), host.dp(10), host.dp(5));
        styleSessionButton(button, SessionPalette.LABEL, SessionPalette.CARD);
        button.setOnClickListener(onClick);
        return button;
    }

    void styleSessionButton(Button button, int foreground, int surface) {
        button.setTextColor(foreground);
        button.setBackground(new RippleDrawable(ColorStateList.valueOf(0x339CB9FF),
                SessionWidgets.shape(host, surface, 10), null));
    }

    private void buildCenterOverlay() {
        centerOverlay = new android.widget.ScrollView(host);
        centerOverlay.setBackground(SessionWidgets.shape(host, SessionPalette.PANEL, 14));
        centerOverlay.setClickable(true);
        LinearLayout content = new LinearLayout(host);
        content.setOrientation(LinearLayout.VERTICAL);
        content.setGravity(Gravity.CENTER_HORIZONTAL);
        int pad = host.dp(15);
        content.setPadding(pad, pad, pad, pad);

        overlayTitle = SessionWidgets.text(host, host.getString(R.string.connect_secure), 18, SessionPalette.LABEL, true);
        overlayTitle.setGravity(Gravity.CENTER);
        overlayTitle.setAccessibilityHeading(true);
        overlayTitle.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        content.addView(overlayTitle);

        overlayMessage = SessionWidgets.text(host, host.getString(R.string.wait_response), 14, SessionPalette.SECONDARY, false);
        overlayMessage.setGravity(Gravity.CENTER);
        overlayMessage.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        overlayMessage.setPadding(0, host.dp(8), 0, host.dp(12));
        content.addView(overlayMessage);

        LinearLayout actions = new LinearLayout(host);
        actions.setGravity(Gravity.CENTER);
        boolean narrow = host.getResources().getConfiguration().fontScale > 1.2f
                || host.getResources().getConfiguration().screenWidthDp < 340;
        if (narrow) actions.setOrientation(LinearLayout.VERTICAL);
        retryButton = sessionButton(host.getString(R.string.retry_now), v -> {
            if (retryAction != null) {
                retryAction.run();
            }
        });
        retryButton.setVisibility(View.GONE);
        styleSessionButton(retryButton, SessionPalette.LABEL, SessionPalette.ACCENT);
        LinearLayout.LayoutParams retryParams = new LinearLayout.LayoutParams(-2, -2);
        retryButton.setMinimumHeight(host.dp(48));
        if (narrow) retryParams.bottomMargin = host.dp(6);
        else retryParams.setMarginEnd(host.dp(6));
        actions.addView(retryButton, retryParams);

        returnButton = sessionButton(host.getString(R.string.cancel_connect), v -> host.finish());
        returnButton.setMinimumHeight(host.dp(48));
        actions.addView(returnButton, new LinearLayout.LayoutParams(-2, -2));
        content.addView(actions);

        centerOverlay.addView(content);
        FrameLayout.LayoutParams overlayParams = new FrameLayout.LayoutParams(-2, -2, Gravity.CENTER);
        overlayParams.setMargins(host.dp(20), host.dp(4), host.dp(20), host.dp(4));
        applicationCover = SessionWidgets.text(host, host.getString(R.string.remote_apps_switching), 16, SessionPalette.LABEL, false);
        applicationCover.setGravity(Gravity.CENTER);
        applicationCover.setBackgroundColor(SessionPalette.BG);
        applicationCover.setVisibility(View.GONE);
        applicationCover.setClickable(true);
        stageLayout.addView(applicationCover, new FrameLayout.LayoutParams(-1, -1));
        stageLayout.addView(centerOverlay, overlayParams);
        centerOverlay.setVisibility(View.GONE);
        connectionProgress = new ConnectionProgressView(host, host::finish);
        stageLayout.addView(connectionProgress, new FrameLayout.LayoutParams(-1, -1));
    }

    void routeChanged() {
        host.engine.diagnosticReport.route(peer.mediaRoute);
        updatePanelStatus();
        if (host.panel.operationsPage == SessionOperations.OperationsPage.CONNECTION) host.panel.refreshOperationsPage(true);
    }

    String liveRouteLabel() {
        return peer.mediaRoute.label(peer.applicationOnly);
    }

    String rttLabel() {
        return peer.latestRttMs >= 0 && Double.isFinite(peer.latestRttMs)
                ? String.format(Locale.US, "%.0f ms", peer.latestRttMs) : "";
    }

    void updatePanelStatus() {
        if (peer.connected && sessionWindow.small()) updateWindowDescription();
        if (!peer.connected || panelStatus == null) return;
        String latency = rttLabel();
        String status = liveRouteLabel();
        if (!latency.isEmpty()) {
            status += " · " + latency;
        }
        if (peer.viewOnly || !peer.hostCanControl) {
            status += " · " + host.getString(R.string.view_only_label);
        }
        String usage = host.getString(R.string.session_received, android.text.format.Formatter.formatShortFileSize(host, peer.receivedPictureBytes));
        if (peer.effectPrivacy) usage += " · " + host.getString(R.string.session_privacy);
        if (peer.meter != null) usage = peer.meter.summary(host) + "\n" + usage;
        panelStatus.setText(status + "\n" + usage);
    }

    void clearDisconnectedSessionUi() {
        if (host.access.disconnectDialog != null && !host.access.exitRequested) host.access.disconnectDialog.dismiss();
        host.tools.remoteApps.reset();
        applicationCover.setVisibility(View.GONE);
        host.tools.terminalPanel.close();
        if (host.engine.accountPINDialog != null) host.engine.accountPINDialog.dismiss();
        host.gameKeys.gameKeysEnabled = false;
        host.gameKeys.clearGameKeys();
        host.engine.stopDecoder();
        host.tools.collaboration.reset();
        peer.collaborationCapabilities = null;
        host.input.touchController.cancelInteractions();
        host.input.virtualMouse.cancel();
        host.panel.finishOperationsClose();
        peer.connected = false;
        host.files.resetTransfers();
        host.engine.bookmark.disconnected();
        host.files.screenshot.invalidate();
        peer.codecs = null;
        peer.meter = null;
        host.panel.relays.reset();
        systemPicture.disconnected();
        if (localWindow()) sessionWindow.showSmall(false, false);
        host.tools.refreshVoicePermissions();
        peer.pictureReady = false;
        peer.mediaCommitted = false;
        peer.remoteAudioEnabled = false;
        peer.latestRttMs = -1;
        peer.mediaRoute.reset();
        host.input.clearAllStickyModifiers();
        host.input.hideSoftKeyboard();
        host.input.touchController.releasePointerCaptureIfHeld();
        cursorView.setCursorVisible(false);
        lastCursorImageSeq = -1;
        cursorView.updateShape(null, 0, 0, 0, 0);
        if (host.tools.sessionAudio != null) host.tools.sessionAudio.suspend();
        updateSessionChrome();
    }

    void applyAspectFitLayout() {
        int containerW = stageLayout.getWidth();
        int containerH = stageLayout.getHeight();
        host.tools.collaboration.geometry(peer.videoWidth, peer.videoHeight);
        if (containerW <= 0 || containerH <= 0 || peer.videoWidth <= 0 || peer.videoHeight <= 0) {
            return;
        }
        double scale = Math.min((double) containerW / peer.videoWidth, (double) containerH / peer.videoHeight);
        int targetW = Math.max(2, (int) Math.round(peer.videoWidth * scale));
        int targetH = Math.max(2, (int) Math.round(peer.videoHeight * scale));
        for (View v : new View[] {surfaceView, cursorView, host.tools.collaboration}) {
            FrameLayout.LayoutParams lp = (FrameLayout.LayoutParams) v.getLayoutParams();
            if (lp.width != targetW || lp.height != targetH) {
                lp.width = targetW;
                lp.height = targetH;
                lp.gravity = Gravity.CENTER;
                v.setLayoutParams(lp);
            }
        }
        cursorView.post(this::updateStageProjection);
    }

    void updateStageProjection() {
        host.input.touchController.onStageLayoutChanged();
        host.input.pointerControls.setPictureHeight(Math.round(cursorView.getHeight() * host.input.touchController.getZoomScale()));
    }

    void showOverlay(String title, String message, String retryLabel,
                             Runnable retry, String returnLabel) {
        if (host.access.exitRequested || host.isFinishing()) return;
        connectionProgress.setVisibility(View.GONE);
        overlayTitle.setText(title);
        overlayMessage.setText(message == null ? "" : message);
        overlayMessage.setVisibility(overlayMessage.length() == 0 ? View.GONE : View.VISIBLE);
        retryAction = retry;
        retryButton.setText(retryLabel);
        retryButton.setVisibility(retry != null ? View.VISIBLE : View.GONE);
        returnButton.setText(returnLabel);
        centerOverlay.setVisibility(View.VISIBLE);
    }

    @SuppressWarnings("deprecation")
    void enterImmersiveFullscreen() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            WindowInsetsController controller = host.getWindow().getInsetsController();
            if (controller != null) {
                controller.hide(WindowInsets.Type.statusBars() | WindowInsets.Type.navigationBars());
                controller.setSystemBarsBehavior(WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
            }
        } else {
            host.getWindow().getDecorView().setSystemUiVisibility(
                    View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                            | View.SYSTEM_UI_FLAG_FULLSCREEN
                            | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                            | View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                            | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION);
        }
    }
}
