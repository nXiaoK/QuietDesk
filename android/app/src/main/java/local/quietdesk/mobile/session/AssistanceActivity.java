package local.quietdesk.mobile.session;

import local.quietdesk.mobile.AppLanguage;
import local.quietdesk.mobile.R;

import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.text.Editable;
import android.text.InputType;
import android.text.TextWatcher;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.view.WindowManager;
import android.view.inputmethod.InputMethodManager;
import android.widget.Button;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.core.NativeBridge;
import local.quietdesk.mobile.MainActivity;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

public final class AssistanceActivity extends Activity implements TouchInputController.Callback {
    private final Handler main = new Handler(Looper.getMainLooper());
    private long handle;
    private boolean control;
    private boolean picture;
    private int width;
    private int height;
    private FrameLayout stage;
    private SurfaceView surface;
    private CursorOverlayView cursor;
    private TouchInputController touch;
    private VideoSurfaceDecoder decoder;
    private ScrollView form;
    private EditText code;
    private EditText keyboard;
    private Button keyboardButton;
    private Button claim;
    private Button end;
    private TextView status;
    private TextView invitation;

    @Override
    protected void attachBaseContext(android.content.Context base) {
        super.attachBaseContext(AppLanguage.wrap(base));
    }

    @Override
    protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        MobileUi ui = new MobileUi(this);
        LinearLayout root = ui.vertical();
        root.setBackgroundColor(ui.page);
        ui.applySystemInsets(root, ui.page, ui.page);

        LinearLayout header = ui.horizontal();
        header.setPadding(ui.dp(16), 0, ui.dp(16), 0);
        TextView title = ui.text(getString(R.string.workspace_assist), 20, ui.text, true);
        title.setAccessibilityHeading(true);
        header.addView(title, new LinearLayout.LayoutParams(0, -2, 1));
        keyboardButton = ui.button(getString(R.string.toolbar_keyboard), false);
        keyboardButton.setVisibility(View.GONE);
        keyboardButton.setOnClickListener(v -> showKeyboard());
        header.addView(keyboardButton, new LinearLayout.LayoutParams(-2, -2));
        end = ui.button(getString(R.string.session_close), false);
        end.setOnClickListener(v -> {
            if (handle == 0) finish();
            else endSession(getString(R.string.assist_ended));
        });
        header.addView(end, new LinearLayout.LayoutParams(-2, -2));
        root.addView(header);

        status = ui.text(getString(R.string.session_assist_intro), 15, ui.text, false);
        status.setPadding(ui.dp(16), ui.dp(8), ui.dp(16), ui.dp(8));
        status.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        root.addView(status);

        invitation = ui.text("", 20, ui.text, true);
        invitation.setPadding(ui.dp(16), ui.dp(8), ui.dp(16), ui.dp(8));
        invitation.setVisibility(View.GONE);
        root.addView(invitation);

        form = new ScrollView(this);
        LinearLayout actions = ui.vertical();
        actions.setPadding(ui.dp(16), ui.dp(8), ui.dp(16), ui.dp(16));
        code = ui.input(getString(R.string.session_assist_code), "", InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_CAP_CHARACTERS
                | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        code.setSingleLine(true);
        code.setSaveEnabled(false);
        code.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        actions.addView(code);
        claim = ui.button(getString(R.string.session_assist_claim), true);
        claim.setEnabled(false);
        claim.setOnClickListener(v -> start(code.getText().toString().trim()));
        code.addTextChangedListener(onText(text -> claim.setEnabled(!text.toString().trim().isEmpty())));
        actions.addView(claim);
        Button create = ui.button(getString(R.string.session_assist_create), false);
        create.setOnClickListener(v -> start(null));
        actions.addView(create);
        Button camera = ui.button(getString(R.string.session_assist_camera), false);
        camera.setOnClickListener(v -> startActivity(new Intent(this, FieldCameraActivity.class)));
        actions.addView(camera);
        Button share = ui.button(getString(R.string.assist_share_personal), false);
        share.setOnClickListener(v -> startActivity(MainActivity.shareIntent(this, true)));
        actions.addView(share);
        form.addView(actions);
        root.addView(form, new LinearLayout.LayoutParams(-1, 0, 1));

        stage = new FrameLayout(this);
        stage.setBackgroundColor(SessionPalette.BG);
        stage.setVisibility(View.GONE);
        FrameLayout zoom = new FrameLayout(this);
        stage.addView(zoom, new FrameLayout.LayoutParams(-1, -1));
        surface = new SurfaceView(this);
        zoom.addView(surface, new FrameLayout.LayoutParams(-1, -1, Gravity.CENTER));
        cursor = new CursorOverlayView(this);
        zoom.addView(cursor, new FrameLayout.LayoutParams(-1, -1, Gravity.CENTER));
        touch = new TouchInputController(this, stage, zoom, cursor, this);
        touch.setTouchMode(TouchInputController.MODE_DIRECT_TOUCH);
        stage.setOnTouchListener((v, event) -> touch.onTouchEvent(event));
        stage.setOnGenericMotionListener((v, event) -> touch.onGenericMotionEvent(event));
        stage.addOnLayoutChangeListener((v, l, t, r, b, ol, ot, or, ob) -> fitVideo());
        surface.getHolder().addCallback(new SurfaceHolder.Callback() {
            @Override public void surfaceCreated(SurfaceHolder holder) { startDecoder(); }
            @Override public void surfaceChanged(SurfaceHolder holder, int format, int w, int h) { }
            @Override public void surfaceDestroyed(SurfaceHolder holder) { stopDecoder(); }
        });
        root.addView(stage, new LinearLayout.LayoutParams(-1, 0, 1));

        keyboard = ui.input(getString(R.string.session_assist_keyboard), "",
                InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        keyboard.setSaveEnabled(false);
        keyboard.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        keyboard.setVisibility(View.GONE);
        keyboard.addTextChangedListener(onText(text -> {
            if (text.length() == 0) return;
            if (canInjectControl()) send("asciiText", command -> command.put("text", text.toString()));
            text.clear();
        }));
        keyboard.setSingleLine(true);
        keyboard.setOnEditorActionListener((v, action, event) -> {
            sendKey(new KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_ENTER));
            sendKey(new KeyEvent(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_ENTER));
            return true;
        });
        root.addView(keyboard);
        setContentView(root);
    }

    private static TextWatcher onText(java.util.function.Consumer<Editable> change) {
        return new TextWatcher() {
            @Override public void beforeTextChanged(CharSequence s, int start, int count, int after) { }
            @Override public void onTextChanged(CharSequence s, int start, int before, int count) { }
            @Override public void afterTextChanged(Editable text) { change.accept(text); }
        };
    }

    private void start(String input) {
        if (handle != 0 || (input != null && input.isEmpty())) return;
        try {
            JSONObject invitation = new JSONObject().put("code", input);
            handle = NativeBridge.viewerStart(new JSONObject().put("assistance", invitation).toString());
        } catch (JSONException error) {
            throw new IllegalStateException(error);
        }
        if (handle == 0) {
            status.setText(R.string.session_assist_sign_in);
            return;
        }
        hideKeyboard(code);
        code.setText("");
        form.setVisibility(View.GONE);
        end.setText(getString(R.string.assist_end));
        main.post(this::poll);
    }

    private void poll() {
        if (handle == 0) return;
        try {
            JSONArray events = new JSONArray(NativeBridge.viewerPollEvents(handle, 24));
            for (int i = 0; i < events.length(); i++) {
                JSONObject event = events.getJSONObject(i);
                switch (event.getString("event")) {
                    case "status" -> {
                        String displayCode = event.optString("code", "");
                        if (event.isNull("code")) displayCode = "";
                        invitation.setText(displayCode.isEmpty() ? "" : getString(R.string.session_assist_invite, displayCode));
                        invitation.setVisibility(displayCode.isEmpty() ? View.GONE : View.VISIBLE);
                        status.setText(event.getString("message"));
                    }
                    case "connected" -> {
                        width = event.getInt("width");
                        height = event.getInt("height");
                        cursor.setRemoteDimensions(width, height);
                        stage.setVisibility(View.VISIBLE);
                        fitVideo();
                        startDecoder();
                    }
                    case "control" -> {
                        boolean allowed = event.getBoolean("allowed");
                        if (control != allowed) touch.cancelInteractions();
                        control = allowed;
                        updatePermission();
                    }
                    case "ended" -> {
                        endSession(event.getString("message"));
                        return;
                    }
                }
            }
        } catch (JSONException error) {
            endSession(getString(R.string.session_assist_invalid));
            return;
        }
        main.postDelayed(this::poll, 50);
    }

    private void startDecoder() {
        if (decoder != null || handle == 0 || width == 0 || !surface.getHolder().getSurface().isValid()) return;
        long current = handle;
        decoder = new VideoSurfaceDecoder(getSystemService(android.os.PowerManager.class), current, surface.getHolder().getSurface(), width, height,
                () -> main.post(() -> {
                    if (handle != current) return;
                    picture = true;
                    updatePermission();
                }));
        decoder.start();
    }

    private void stopDecoder() {
        if (decoder != null) {
            decoder.stop();
            decoder = null;
        }
    }

    private void fitVideo() {
        if (width <= 0 || height <= 0 || stage.getWidth() == 0 || stage.getHeight() == 0) return;
        double scale = Math.min((double) stage.getWidth() / width, (double) stage.getHeight() / height);
        int w = Math.max(2, (int) Math.round(width * scale));
        int h = Math.max(2, (int) Math.round(height * scale));
        surface.setLayoutParams(new FrameLayout.LayoutParams(w, h, Gravity.CENTER));
        cursor.setLayoutParams(new FrameLayout.LayoutParams(w, h, Gravity.CENTER));
        cursor.post(touch::onStageLayoutChanged);
    }

    private void updatePermission() {
        if (picture) status.setText(control ? R.string.session_assist_control : R.string.session_assist_view);
        keyboardButton.setVisibility(canInjectControl() ? View.VISIBLE : View.GONE);
        if (!canInjectControl() && keyboard.getVisibility() == View.VISIBLE) {
            hideKeyboard(keyboard);
            keyboard.setVisibility(View.GONE);
        }
        touch.updateCursorVisibility();
    }

    private void showKeyboard() {
        if (!canInjectControl()) return;
        keyboard.setVisibility(View.VISIBLE);
        keyboard.requestFocus();
        ((InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE)).showSoftInput(keyboard, InputMethodManager.SHOW_IMPLICIT);
    }

    private void hideKeyboard(View editor) {
        ((InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE)).hideSoftInputFromWindow(editor.getWindowToken(), 0);
        editor.clearFocus();
    }

    @Override
    public boolean dispatchKeyEvent(KeyEvent event) {
        if (event.getKeyCode() != KeyEvent.KEYCODE_BACK && event.getDeviceId() > 0 && sendKey(event)) return true;
        return super.dispatchKeyEvent(event);
    }

    private boolean sendKey(KeyEvent event) {
        int action = event.getAction();
        if (!canInjectControl() || (action != KeyEvent.ACTION_DOWN && action != KeyEvent.ACTION_UP)) return false;
        return send("androidKey", command -> command.put("keyCode", event.getKeyCode())
                .put("down", action == KeyEvent.ACTION_DOWN).put("repeat", event.getRepeatCount() > 0)
                .put("metaState", event.getMetaState()).put("stickyFlags", 0));
    }

    private interface CommandFields { void apply(JSONObject command) throws JSONException; }

    private boolean send(String operation, CommandFields fields) {
        try {
            JSONObject command = new JSONObject().put("op", operation);
            fields.apply(command);
            return NativeBridge.viewerCommand(handle, command.toString()) == 0;
        } catch (JSONException error) {
            return false;
        }
    }

    private void endSession(String reason) {
        if (handle == 0) return;
        NativeBridge.viewerStop(handle);
        handle = 0;
        main.removeCallbacksAndMessages(null);
        control = false;
        picture = false;
        width = height = 0;
        touch.cancelInteractions();
        touch.releasePointerCaptureIfHeld();
        touch.resetZoom();
        updatePermission();
        stage.setVisibility(View.GONE);
        stopDecoder();
        invitation.setText("");
        invitation.setVisibility(View.GONE);
        form.setVisibility(View.VISIBLE);
        end.setText(R.string.session_close);
        status.setText(reason);
    }

    @Override protected void onStop() {
        endSession(getString(R.string.assist_background));
        super.onStop();
    }

    @Override public long sessionHandle() { return handle; }
    @Override public boolean canInjectControl() { return handle != 0 && control && picture; }
    @Override public long activeModifierFlags() { return 0; }
    @Override public void consumeOneShotModifiers() { }
    @Override public int remoteWidth() { return width; }
    @Override public int remoteHeight() { return height; }
    @Override public boolean supportsRelativeMouse() { return false; }
    @Override public void onZoomChanged(float scale) { }
    @Override public void onDragChanged(boolean dragging) { }
}
