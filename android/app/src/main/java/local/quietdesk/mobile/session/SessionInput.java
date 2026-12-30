package local.quietdesk.mobile.session;

import android.content.Context;
import android.content.res.ColorStateList;
import android.content.res.Configuration;
import android.graphics.drawable.RippleDrawable;
import android.os.Build;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.View;
import android.view.inputmethod.InputMethodManager;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;
import local.quietdesk.mobile.R;
import org.json.JSONObject;

/** Touch, pointer, keyboard, IME and modifier state. Owns all input release paths. */
final class SessionInput implements TouchInputController.Callback {
    private final SessionActivity host;
    private final SessionState peer;
    private static final long FLAG_CONTROL = (1L << 18) | 0x01L;
    private static final long FLAG_SHIFT = (1L << 17) | 0x02L;
    private static final long FLAG_OPTION = (1L << 19) | 0x20L;
    private static final long FLAG_COMMAND = (1L << 20) | 0x08L;
    private static final long FLAG_WINDOWS = (1L << 20) | 0x10L;
    private static final long[] WINDOWS_VIRTUAL_MODIFIERS = {FLAG_CONTROL, FLAG_SHIFT, FLAG_OPTION, FLAG_WINDOWS};
    private static final int[] WINDOWS_VIRTUAL_MODIFIER_KEYS = {0x3B, 0x38, 0x3A, 0x36};
    TouchInputController touchController;
    RemoteImeInput hiddenImeInput;
    LinearLayout keyboardPanel;
    KeyboardTabs keyboardTabs;
    private LinearLayout computerKeys;
    ScrollView computerKeyScroller;
    Button inputMethodTab;
    Button computerKeyboardTab;
    Button remoteInputSourceButton;
    PointerControlsView pointerControls;
    VirtualMouseView virtualMouse;
    TextView draggingLabel;
    boolean keyboardPanelVisible;
    boolean computerKeyboardSelected;
    boolean functionPage;
    private boolean combinationMode;
    boolean expandedVirtualMouse;
    boolean showVirtualMouse = true;
    boolean showPointerButtons = true;
    boolean keyboardRequested;
    boolean keyboardVisible;
    private Button cmdModBtn;
    private Button ctrlModBtn;
    private Button optModBtn;
    private Button shiftModBtn;
    private int stickyCmd;
    private int stickyCtrl;
    private int stickyOpt;
    private int stickyShift;

    SessionInput(SessionActivity host) {
        this.host = host;
        this.peer = host.peer;
    }

    void setupHiddenImeField() {
        hiddenImeInput = new RemoteImeInput(host, this::canForwardIme, this::handleCommittedImeText,
                key -> sendMacKeyTap(key, 0L)) {
            @Override
            public boolean onKeyPreIme(int keyCode, KeyEvent event) {
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R
                        && keyCode == KeyEvent.KEYCODE_BACK && event.getAction() == KeyEvent.ACTION_UP) {
                    keyboardRequested = false;
                    keyboardPanelVisible = false;
                    discard();
                    host.scene.updateSessionChrome();
                }
                return super.onKeyPreIme(keyCode, event);
            }
        };
        hiddenImeInput.setAlpha(0f);
        FrameLayout.LayoutParams imeLp = new FrameLayout.LayoutParams(host.dp(2), host.dp(2), Gravity.TOP | Gravity.START);
        host.scene.stageLayout.addView(hiddenImeInput, imeLp);
    }

    private boolean canForwardIme() {
        return canInjectControl() && keyboardPanelVisible && !computerKeyboardSelected
                && host.hasWindowFocus() && hiddenImeInput.hasFocus();
    }

    void discardImeText() {
        if (hiddenImeInput != null) hiddenImeInput.discard();
    }

    void buildMouseControls() {
        pointerControls = new PointerControlsView(host, touchController, touchController::rollMouseWheel, () -> {
            expandedVirtualMouse = true;
            updateMouseControls();
            virtualMouse.post(() -> {
                virtualMouse.positionPointer();
                host.scene.updateStageProjection();
            });
        });
        host.scene.stageLayout.addView(pointerControls, new FrameLayout.LayoutParams(-1, -1));
        virtualMouse = new VirtualMouseView(host, new VirtualMouseView.Actions() {
            @Override public boolean move(float x, float y, boolean dragging) {
                return !host.panel.operationsVisible && touchController.movePointerToStagePoint(x, y, dragging);
            }
            @Override public void button(int button, boolean down) {
                touchController.setMouseButtonDown(button, down);
            }
            @Override public void resetClicks() { touchController.resetMouseClicks(); }
            @Override public void wheel(int x, int y) { touchController.rollMouseWheel(x, y); }
            @Override public void handle(boolean active) { host.scene.cursorView.setMovingHandle(active); }
            @Override public void close() {
                virtualMouse.cancel();
                expandedVirtualMouse = false;
                updateMouseControls();
            }
        });
        host.scene.stageLayout.addView(virtualMouse, new FrameLayout.LayoutParams(
                host.dp(VirtualMouseGeometry.BODY_WIDTH + VirtualMouseGeometry.CLOSE_WIDTH),
                host.dp(VirtualMouseGeometry.BODY_HEIGHT + VirtualMouseGeometry.WHEEL_SPACE), Gravity.TOP | Gravity.LEFT));

        draggingLabel = SessionWidgets.text(host, host.getString(R.string.session_input_drag), 16, SessionPalette.LABEL, true);
        draggingLabel.setPadding(host.dp(12), host.dp(6), host.dp(12), host.dp(6));
        draggingLabel.setBackground(SessionWidgets.shape(host, SessionPalette.HINT, 6));
        draggingLabel.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        FrameLayout.LayoutParams draggingParams = new FrameLayout.LayoutParams(-2, -2, Gravity.TOP | Gravity.START);
        draggingParams.topMargin = host.dp(10);
        draggingParams.leftMargin = host.dp(10);
        host.scene.stageLayout.addView(draggingLabel, draggingParams);
        draggingLabel.setVisibility(View.GONE);
    }

    void updateMouseControls() {
        boolean direct = touchController.getTouchMode() == TouchInputController.MODE_DIRECT_TOUCH;
        boolean directExpanded = direct && showVirtualMouse && expandedVirtualMouse;
        boolean available = host.scene.hudExpanded && canInjectControl() && !keyboardPanelVisible
                && !host.gameKeys.gameKeysEnabled && !host.tools.collaboration.isDrawing();
        boolean show = available && !host.panel.operationsVisible;
        if (!show && directExpanded) virtualMouse.cancel();
        virtualMouse.setEnabled(show && directExpanded);
        virtualMouse.setImportantForAccessibility(show && directExpanded ? View.IMPORTANT_FOR_ACCESSIBILITY_YES
                : View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS);
        virtualMouse.setVisibility(available && directExpanded ? View.VISIBLE : View.GONE);
        pointerControls.setMode(direct, showVirtualMouse);
        pointerControls.setVisibility(show && (direct ? showVirtualMouse && !directExpanded : showPointerButtons) ? View.VISIBLE : View.GONE);
        touchController.setDirectMouseExpanded(available && directExpanded);
    }

    void buildKeyboardPanel(LinearLayout root) {
        keyboardPanel = new LinearLayout(host);
        keyboardPanel.setOrientation(LinearLayout.VERTICAL);
        keyboardPanel.setBackgroundColor(SessionPalette.KEYBOARD_BG);
        KeyboardTabs tabs = keyboardTabs = new KeyboardTabs(host);
        tabs.setGravity(Gravity.CENTER_VERTICAL);
        tabs.setBackgroundColor(SessionPalette.KEYBOARD_TABS);
        inputMethodTab = host.scene.sessionButton(host.getString(R.string.session_input_ime), v -> switchKeyboard(false));
        computerKeyboardTab = host.scene.sessionButton(host.getString(R.string.session_input_computer), v -> switchKeyboard(true));
        inputMethodTab.setTextSize(17);
        computerKeyboardTab.setTextSize(17);
        tabs.addView(inputMethodTab, new LinearLayout.LayoutParams(0, -1, 1f));
        tabs.addView(computerKeyboardTab, new LinearLayout.LayoutParams(0, -1, 1f));
        remoteInputSourceButton = host.scene.sessionButton(host.getString(R.string.session_input_language), v -> switchRemoteInputSource());
        remoteInputSourceButton.setContentDescription(host.getString(R.string.op_source));
        remoteInputSourceButton.setPadding(0, 0, 0, 0);
        host.scene.styleSessionButton(remoteInputSourceButton, SessionPalette.KEYBOARD_ACCENT, SessionPalette.KEYBOARD_TABS);
        tabs.addView(remoteInputSourceButton, new LinearLayout.LayoutParams(host.dp(56), -1));
        TextView close = SessionWidgets.text(host, "×", 26, SessionPalette.KEYBOARD_TABS, true);
        close.setGravity(Gravity.CENTER);
        close.setIncludeFontPadding(false);
        close.setContentDescription(host.getString(R.string.session_input_close));
        close.setBackground(SessionWidgets.shape(host, SessionPalette.CLOSE_DISC, 24));
        close.setOnClickListener(v -> {
            hideSoftKeyboard();
            host.scene.updateSessionChrome();
        });
        FrameLayout closeTarget = new FrameLayout(host);
        closeTarget.addView(close, new FrameLayout.LayoutParams(host.dp(26), host.dp(26), Gravity.CENTER));
        tabs.addView(closeTarget, new LinearLayout.LayoutParams(host.dp(58), -1));
        keyboardPanel.addView(tabs, new LinearLayout.LayoutParams(-1, host.dp(46)));

        computerKeys = new LinearLayout(host);
        computerKeys.setOrientation(LinearLayout.VERTICAL);
        computerKeys.setPadding(host.dp(8), host.dp(8), host.dp(8), host.dp(8));
        computerKeyScroller = new ScrollView(host) {
            @Override
            protected void onMeasure(int widthMeasureSpec, int heightMeasureSpec) {
                Configuration configuration = getResources().getConfiguration();
                if (configuration.orientation == Configuration.ORIENTATION_LANDSCAPE) {
                    int heightLimit = Math.max(host.dp(72), host.dp(configuration.screenHeightDp * 70 / 100 - 46) - keyboardPanel.getPaddingBottom());
                    int size = View.MeasureSpec.getMode(heightMeasureSpec) == View.MeasureSpec.UNSPECIFIED
                            ? heightLimit : Math.min(View.MeasureSpec.getSize(heightMeasureSpec), heightLimit);
                    heightMeasureSpec = View.MeasureSpec.makeMeasureSpec(size, View.MeasureSpec.AT_MOST);
                }
                super.onMeasure(widthMeasureSpec, heightMeasureSpec);
            }
        };
        computerKeyScroller.addView(computerKeys, new ScrollView.LayoutParams(-1, -2));
        keyboardPanel.addView(computerKeyScroller, new LinearLayout.LayoutParams(-1, -2));
        buildComputerKeys(false);
        root.addView(keyboardPanel, new LinearLayout.LayoutParams(-1, -2));
    }

    void buildComputerKeys(boolean functionPage) {
        this.functionPage = functionPage;
        computerKeys.removeAllViews();
        LinearLayout modifiers = new LinearLayout(host);
        modifiers.setGravity(Gravity.CENTER_VERTICAL);
        CheckBox combinations = new CheckBox(host);
        combinations.setText(R.string.session_input_combo);
        combinations.setTextSize(17);
        combinations.setTextColor(combinationMode ? SessionPalette.KEYBOARD_ACCENT : SessionPalette.COMBO_LABEL);
        combinations.setButtonTintList(ColorStateList.valueOf(combinationMode ? SessionPalette.CHECKBOX_ON : SessionPalette.CHECKBOX_BORDER));
        combinations.setChecked(combinationMode);
        combinations.setOnCheckedChangeListener((button, checked) -> {
            combinationMode = checked;
            clearAllStickyModifiers();
            button.setTextColor(checked ? SessionPalette.KEYBOARD_ACCENT : SessionPalette.COMBO_LABEL);
            button.setButtonTintList(ColorStateList.valueOf(checked ? SessionPalette.CHECKBOX_ON : SessionPalette.CHECKBOX_BORDER));
            if (checked) showCombinationToast();
        });
        modifiers.addView(combinations, new LinearLayout.LayoutParams(0, host.dp(keyHeight()), 2.3f));
        ctrlModBtn = desktopKeyButton("Control", v -> toggleModifier(0));
        shiftModBtn = desktopKeyButton("Shift", v -> toggleModifier(1));
        optModBtn = desktopKeyButton("Option", v -> toggleModifier(2));
        cmdModBtn = desktopKeyButton("⌘", v -> toggleModifier(3));
        for (Button button : new Button[] {ctrlModBtn, shiftModBtn, optModBtn, cmdModBtn}) {
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, host.dp(keyHeight()), 1f);
            lp.leftMargin = host.dp(3);
            modifiers.addView(button, lp);
        }
        refreshModifierPills();
        computerKeys.addView(modifiers, new LinearLayout.LayoutParams(-1, -2));

        LinearLayout letters = SessionWidgets.column(host);
        addDesktopKeyRow(letters, new String[] {"1", "2", "3", "4", "5", "6", "7", "8", "9", "0"},
                new int[] {0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19, 0x1D});
        addDesktopKeyRow(letters, new String[] {"Q", "W", "E", "R", "T", "Y", "U", "I", "O", "P"},
                new int[] {0x0C, 0x0D, 0x0E, 0x0F, 0x11, 0x10, 0x20, 0x22, 0x1F, 0x23});
        addDesktopKeyRow(letters, new String[] {"A", "S", "D", "F", "G", "H", "J", "K", "L", "⌫"},
                new int[] {0x00, 0x01, 0x02, 0x03, 0x05, 0x04, 0x26, 0x28, 0x25, 0x33});
        addDesktopKeyRow(letters, new String[] {"Z", "X", "C", "V", "B", "N", "M", "Space", "Enter"},
                new int[] {0x06, 0x07, 0x08, 0x09, 0x0B, 0x2D, 0x2E, 0x31, 0x24});
        LinearLayout functions = SessionWidgets.column(host);
        addDesktopKeyRow(functions, new String[] {"_ -", "+ =", "{ [", "} ]", "| \\", ": ;", "\" '", "< ,", "> .", "? /"},
                new int[] {0x1B, 0x18, 0x21, 0x1E, 0x2A, 0x29, 0x27, 0x2B, 0x2F, 0x2C});
        addDesktopKeyRow(functions, new String[] {"F1", "F2", "F3", "F4", "~ `", "Esc", "Tab", "⌫", "⏎"},
                new int[] {0x7A, 0x78, 0x63, 0x76, 0x32, 0x35, 0x30, 0x33, 0x24});
        addDesktopKeyRow(functions, new String[] {"F5", "F6", "F7", "F8", "Home", "End", "PgUp", "PgDn", "Del"},
                new int[] {0x60, 0x61, 0x62, 0x64, 0x73, 0x77, 0x74, 0x79, 0x75});
        addDesktopKeyRow(functions, new String[] {"F9", "F10", "F11", "F12", "Space", "←", "↑", "↓", "→"},
                new int[] {0x65, 0x6D, 0x67, 0x6F, 0x31, 0x7B, 0x7E, 0x7D, 0x7C});
        LinearLayout dots = new LinearLayout(host);
        dots.setGravity(Gravity.CENTER);
        KeyboardPager pager = new KeyboardPager(host, letters, functions, functionPage ? 1 : 0, index -> {
            this.functionPage = index == 1;
            for (int i = 0; i < dots.getChildCount(); i++) {
                FrameLayout target = (FrameLayout) dots.getChildAt(i);
                target.setSelected(index == i);
                target.getChildAt(0).setBackground(SessionWidgets.shape(host,
                        index == i ? SessionPalette.PAGE_DOT_ON : SessionPalette.PAGE_DOT_OFF, 2));
            }
        });
        computerKeys.addView(pager, new LinearLayout.LayoutParams(-1, -2));
        for (int i = 0; i < 2; i++) {
            final boolean page = i == 1;
            View dot = new View(host);
            dot.setBackground(SessionWidgets.shape(host, page == functionPage ? SessionPalette.PAGE_DOT_ON : SessionPalette.PAGE_DOT_OFF, 2));
            FrameLayout target = new FrameLayout(host);
            target.setContentDescription(page ? host.getString(R.string.session_input_second) : host.getString(R.string.session_input_first));
            target.setSelected(page == functionPage);
            target.setOnClickListener(v -> pager.select(page ? 1 : 0));
            target.addView(dot, new FrameLayout.LayoutParams(host.dp(18), host.dp(4), Gravity.CENTER));
            LinearLayout.LayoutParams targetParams = new LinearLayout.LayoutParams(host.dp(36), host.dp(keyHeight() == 30 ? 26 : 44));
            dots.addView(target, targetParams);
        }
        computerKeys.addView(dots);
    }

    private int keyHeight() {
        return host.getResources().getConfiguration().orientation == Configuration.ORIENTATION_LANDSCAPE ? 30 : 46;
    }

    private void addDesktopKeyRow(LinearLayout page, String[] labels, int[] codes) {
        LinearLayout row = new LinearLayout(host);
        for (int i = 0; i < labels.length; i++) {
            int code = codes[i];
            Button button = desktopKeyButton(labels[i], v -> sendDesktopKeyboardKey(code));
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, host.dp(keyHeight()), "Space".equals(labels[i]) || "Enter".equals(labels[i]) ? 2f : 1f);
            if (i > 0) lp.leftMargin = host.dp(6);
            row.addView(button, lp);
        }
        LinearLayout.LayoutParams rowParams = new LinearLayout.LayoutParams(-1, -2);
        rowParams.topMargin = host.dp(6);
        page.addView(row, rowParams);
    }

    private Button desktopKeyButton(String label, View.OnClickListener action) {
        Button button = host.scene.sessionButton(label, action);
        button.setMinimumWidth(0);
        button.setMinWidth(0);
        button.setMinimumHeight(0);
        button.setMinHeight(0);
        button.setPadding(host.dp(3), 0, host.dp(3), 0);
        button.setSingleLine(true);
        button.setTextSize(label.length() == 1 ? 20 : label.length() <= 3 ? 16 : 15);
        button.setTextColor(SessionPalette.KEY_LABEL);
        button.setAutoSizeTextTypeUniformWithConfiguration(9, label.length() == 1 ? 20 : 16, 1, TypedValue.COMPLEX_UNIT_SP);
        button.setBackground(new RippleDrawable(ColorStateList.valueOf(0x663A7DFF),
                SessionWidgets.shape(host, SessionPalette.KEYBOARD_TABS, 6), null));
        return button;
    }

    private void showCombinationToast() {
        host.scene.showTransientMessage(host.getString(R.string.session_input_combo_hint,
                "windows".equals(peer.hostPlatform) ? "Ctrl/Shift/Alt/Win" : "Control/Shift/Option/⌘"), SessionPalette.KEYBOARD_ACCENT, 2500);
    }

    private void toggleModifier(int index) {
        int state = switch (index) {
            case 0 -> stickyCtrl;
            case 1 -> stickyShift;
            case 2 -> stickyOpt;
            default -> stickyCmd;
        };
        if (!combinationMode) {
            clearAllStickyModifiers();
        }
        int next = combinationMode ? (state + 1) % 3 : (state == 0 ? 1 : 0);
        switch (index) {
            case 0 -> stickyCtrl = next;
            case 1 -> stickyShift = next;
            case 2 -> stickyOpt = next;
            default -> stickyCmd = next;
        }
        refreshModifierPills();
    }

    void styleKeyboardTab(Button button, boolean selected) {
        button.setTextColor(selected ? SessionPalette.KEYBOARD_ACCENT : SessionPalette.KEY_LABEL);
        button.setBackground(SessionWidgets.shape(host, SessionPalette.KEYBOARD_TABS, 0));
        button.setSelected(selected);
    }

    void refreshModifierPills() {
        boolean windows = "windows".equals(peer.hostPlatform);
        styleModButton(cmdModBtn, windows ? "Win" : "⌘", stickyCmd);
        styleModButton(ctrlModBtn, windows ? "Ctrl" : "Control", stickyCtrl);
        styleModButton(optModBtn, windows ? "Alt" : "Option", stickyOpt);
        styleModButton(shiftModBtn, "Shift", stickyShift);
    }

    private void styleModButton(Button button, String label, int state) {
        button.setText(state == 2 ? label + "•" : label);
        button.setTextColor(state != 0 ? SessionPalette.LABEL : SessionPalette.MODIFIER_LABEL);
        button.setBackground(SessionWidgets.shape(host, state != 0 ? SessionPalette.ACCENT : SessionPalette.KEYBOARD_TABS,
                6, combinationMode ? SessionPalette.KEYBOARD_ACCENT : 0));
    }

    boolean handleHardwareKey(KeyEvent event) {
        int keyCode = event.getKeyCode();
        if (host.tools.talkButton != null && host.tools.talkButton.hasFocus() && (keyCode == KeyEvent.KEYCODE_ENTER
                || keyCode == KeyEvent.KEYCODE_SPACE || keyCode == KeyEvent.KEYCODE_DPAD_CENTER)) {
            if (event.getAction() == KeyEvent.ACTION_DOWN && event.getRepeatCount() == 0) host.tools.beginTalk();
            if (event.getAction() == KeyEvent.ACTION_UP) host.tools.sessionAudio.stopTalking();
            return true;
        }
        if (keyCode == KeyEvent.KEYCODE_BACK || keyCode == KeyEvent.KEYCODE_VOLUME_UP
                || keyCode == KeyEvent.KEYCODE_VOLUME_DOWN
                || keyCode == KeyEvent.KEYCODE_VOLUME_MUTE) {
            return false;
        }
        if (keyCode == KeyEvent.KEYCODE_ESCAPE && event.getAction() == KeyEvent.ACTION_DOWN) {
            touchController.releasePointerCaptureIfHeld();
        }
        if (canForwardIme()) return false;
        if (host.gameKeys.canUseGameKeys() && event.getDeviceId() > 0) return true;
        if (!host.panel.operationsVisible && canInjectControl() && event.getDeviceId() > 0) {
            boolean down = event.getAction() == KeyEvent.ACTION_DOWN;
            if (down || event.getAction() == KeyEvent.ACTION_UP) {
                try {
                    JSONObject cmd = new JSONObject();
                    cmd.put("op", "androidKey");
                    cmd.put("keyCode", keyCode);
                    cmd.put("down", down);
                    cmd.put("repeat", event.getRepeatCount() > 0);
                    cmd.put("metaState", event.getMetaState());
                    cmd.put("stickyFlags", activeModifierFlags());
                    if (host.engine.sendCommandJson(cmd.toString())) {
                        if (!down) {
                            consumeOneShotModifiers();
                        }
                        return true;
                    }
                } catch (Exception ignored) {
                }
            }
        }
        return false;
    }

    void handleCommittedImeText(String text, boolean submitReturn) {
        handleCommittedImeText(text, submitReturn, false);
    }

    void handleCommittedImeText(String text, boolean submitReturn, boolean composed) {
        if (!canInjectControl() || text == null || text.isEmpty()) {
            return;
        }
        boolean hasNonShiftSticky = stickyCmd != 0 || stickyCtrl != 0 || stickyOpt != 0;
        boolean singleAscii = text.length() == 1 && text.charAt(0) < 128;

        try {
            if (peer.supportsTypeText && (composed || !singleAscii || (!hasNonShiftSticky && submitReturn))) {
                JSONObject cmd = new JSONObject();
                cmd.put("op", "typeText");
                cmd.put("text", text);
                cmd.put("submitReturn", submitReturn);
                host.engine.sendCommandJson(cmd.toString());
                consumeOneShotModifiers();
                return;
            }
            JSONObject cmd = new JSONObject();
            cmd.put("op", "asciiText");
            cmd.put("text", text);
            cmd.put("stickyFlags", composed ? 0L : activeModifierFlags());
            host.engine.sendCommandJson(cmd.toString());
            if (submitReturn) {
                sendMacKeyTap(0x24, 0L);
            }
            consumeOneShotModifiers();
        } catch (Exception ignored) {
        }
    }

    private void sendMacKeyTap(int macKeyCode, long flags) {
        if (!canInjectControl()) {
            return;
        }
        sendMacKey(macKeyCode, true, flags);
        sendMacKey(macKeyCode, false, flags);
        consumeOneShotModifiers();
    }

    private void sendMacKey(int code, boolean down, long flags) {
        try {
            JSONObject key = new JSONObject();
            key.put("op", "macKey");
            key.put("keyCode", code);
            key.put("down", down);
            key.put("repeat", false);
            key.put("flags", flags);
            host.engine.sendCommandJson(key.toString());
        } catch (Exception ignored) {
        }
    }

    private void sendDesktopKeyboardKey(int code) {
        if (!canInjectControl()) {
            return;
        }
        long flags = activeModifierFlags();
        if (!"windows".equals(peer.hostPlatform) || flags == 0) {
            sendMacKeyTap(code, flags);
            return;
        }

        // Windows maintains a modifier state across events. Explicit key edges keep one-shot
        // combinations from affecting later input. The right Command wire key maps to Win.
        for (int i = 0; i < WINDOWS_VIRTUAL_MODIFIERS.length; i++) {
            long modifier = WINDOWS_VIRTUAL_MODIFIERS[i];
            if ((flags & modifier) != 0) {
                sendMacKey(WINDOWS_VIRTUAL_MODIFIER_KEYS[i], true, flags);
            }
        }
        sendMacKeyTap(code, flags);
        for (int i = WINDOWS_VIRTUAL_MODIFIERS.length - 1; i >= 0; i--) {
            long modifier = WINDOWS_VIRTUAL_MODIFIERS[i];
            if ((flags & modifier) != 0) {
                flags &= ~modifier;
                sendMacKey(WINDOWS_VIRTUAL_MODIFIER_KEYS[i], false, flags);
            }
        }
    }

    void toggleKeyboardPanel() {
        if (keyboardPanelVisible) {
            hideSoftKeyboard();
            host.scene.updateSessionChrome();
        } else {
            switchKeyboard(false);
        }
    }

    private void switchKeyboard(boolean computer) {
        if (!canInjectControl()) {
            return;
        }
        host.panel.closeOperations();
        keyboardPanelVisible = true;
        computerKeyboardSelected = computer;
        host.scene.updateSessionChrome();
        if (computer) {
            dismissInputMethod();
        } else {
            hiddenImeInput.post(() -> {
                if (!keyboardPanelVisible || computerKeyboardSelected || !canInjectControl()) {
                    return;
                }
                InputMethodManager imm = (InputMethodManager) host.getSystemService(Context.INPUT_METHOD_SERVICE);
                if (imm != null && hiddenImeInput.requestFocus()) {
                    host.engine.sendCommandJson("{\"op\":\"releaseInput\"}");
                    discardImeText();
                    keyboardRequested = imm.showSoftInput(hiddenImeInput, InputMethodManager.SHOW_IMPLICIT);
                }
            });
        }
    }

    private void dismissInputMethod() {
        discardImeText();
        if (keyboardRequested || keyboardVisible || hiddenImeInput.hasFocus()) {
            InputMethodManager imm = (InputMethodManager) host.getSystemService(Context.INPUT_METHOD_SERVICE);
            if (imm != null) {
                imm.hideSoftInputFromWindow(hiddenImeInput.getWindowToken(), 0);
            }
            host.scene.stageLayout.requestFocus();
        }
        keyboardRequested = false;
    }

    void hideSoftKeyboard() {
        keyboardPanelVisible = false;
        dismissInputMethod();
    }

    @Override
    public long sessionHandle() {
        return host.engine.sessionHandle;
    }

    @Override
    public boolean canInjectControl() {
        return peer.pictureReady && !host.tools.remoteApps.blocksInput() && host.tools.mayLaunchApplication();
    }

    boolean canSwitchRemoteInputSource() {
        return peer.supportsInputActions && (!host.tools.remoteApps.scoped() || peer.supportsApplicationInputActions) && canInjectControl();
    }

    void switchRemoteInputSource() {
        if (canSwitchRemoteInputSource()) host.engine.sendCommandJson("{\"op\":\"inputAction\",\"action\":\"switchInputSource\"}");
    }

    @Override
    public long activeModifierFlags() {
        long flags = 0L;
        if (stickyCmd != 0) flags |= "windows".equals(peer.hostPlatform) ? FLAG_WINDOWS : FLAG_COMMAND;
        if (stickyCtrl != 0) flags |= FLAG_CONTROL;
        if (stickyOpt != 0) flags |= FLAG_OPTION;
        if (stickyShift != 0) flags |= FLAG_SHIFT;
        return flags;
    }

    @Override
    public void consumeOneShotModifiers() {
        boolean changed = false;
        if (stickyCmd == 1) { stickyCmd = 0; changed = true; }
        if (stickyCtrl == 1) { stickyCtrl = 0; changed = true; }
        if (stickyOpt == 1) { stickyOpt = 0; changed = true; }
        if (stickyShift == 1) { stickyShift = 0; changed = true; }
        if (changed) {
            host.runOnUiThread(this::refreshModifierPills);
        }
    }

    void clearAllStickyModifiers() {
        stickyCmd = 0;
        stickyCtrl = 0;
        stickyOpt = 0;
        stickyShift = 0;
        refreshModifierPills();
    }

    @Override
    public int remoteWidth() {
        return peer.videoWidth;
    }

    @Override
    public int remoteHeight() {
        return peer.videoHeight;
    }

    @Override
    public boolean supportsRelativeMouse() {
        return peer.supportsRelativeMouse && !host.tools.remoteApps.scoped();
    }

    @Override
    public void onZoomChanged(float scale) {
        pointerControls.setPictureHeight(Math.round(host.scene.cursorView.getHeight() * scale));
        host.scene.updateZoomReset();
        host.panel.refreshOperationsPage(true);
    }

    @Override
    public void onDragChanged(boolean dragging) {
        draggingLabel.setVisibility(dragging ? View.VISIBLE : View.GONE);
        host.scene.updateZoomReset();
    }

    @Override public void onVirtualMouseProjection(float[] tip) {
        virtualMouse.project(tip);
        host.scene.positionZoomReset();
    }

    void onCursor(JSONObject ev) {
        long seq = ev.optLong("imageSeq", 0L);
        if (seq != host.scene.lastCursorImageSeq) {
            boolean hasImage = ev.optBoolean("hasImage", false);
            byte[] png = hasImage ? host.engine.cursorImage(seq) : null;
            // A newer shape may already be queued. Never combine its PNG with this hotspot.
            if (!hasImage || png != null) {
                host.scene.lastCursorImageSeq = seq;
                host.scene.cursorView.updateShape(png,
                        ev.optDouble("logicalWidth", 16.0), ev.optDouble("logicalHeight", 24.0),
                        ev.optDouble("hotSpotX", 0.0), ev.optDouble("hotSpotY", 0.0));
            }
        }
        if (ev.optBoolean("positionChanged", true) && ev.optBoolean("inDisplay", false)
                && !virtualMouse.interacting()) {
            touchController.updateHostPosition(ev.optDouble("x", 0.5), ev.optDouble("y", 0.5));
        }
    }

    void onInputActionTimeout(JSONObject ev) {
        if (host.tools.remoteApps.scoped() && canInjectControl()) {
            String message = ev.optString("message", host.getString(R.string.session_input_timeout));
            host.scene.showTransientMessage(message.substring(0, Math.min(message.length(), 160)), SessionPalette.LABEL, 3000);
        }
    }

    void onTypeTextResult(JSONObject ev) {
        String err = ev.isNull("error") ? null : ev.optString("error", null);
        if (err != null && !err.isEmpty()) {
            Toast.makeText(host, host.getString(R.string.session_input_typing_error, err), Toast.LENGTH_SHORT).show();
        }
    }
}
