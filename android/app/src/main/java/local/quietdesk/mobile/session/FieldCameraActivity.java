package local.quietdesk.mobile.session;

import android.Manifest;
import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.RectF;
import android.hardware.camera2.CameraAccessException;
import android.hardware.camera2.CameraManager;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.text.InputType;
import android.view.Surface;
import android.view.MotionEvent;
import android.view.KeyEvent;
import android.view.View;
import android.view.WindowManager;
import android.view.inputmethod.InputMethodManager;
import android.widget.AdapterView;
import android.widget.ArrayAdapter;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.Spinner;
import android.widget.TextView;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import local.quietdesk.mobile.AppLanguage;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.core.NativeBridge;
import local.quietdesk.mobile.qr.QrScannerActivity;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

public final class FieldCameraActivity extends Activity {
    private static final int SCAN = 1;
    private static final int CAMERA_PERMISSION = 2;
    private static final int MICROPHONE_PERMISSION = 3;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final Runnable pollTask = this::poll;
    private long handle;
    private long lastSample;
    private String technician;
    private String pendingConsent;
    private boolean admitted;
    private boolean frozen;
    private boolean ready;
    private boolean resetting;
    private FieldCameraCapture capture;
    private FieldCameraCapture.Lens activeLens;
    private int activeRotation;
    private List<FieldCameraCapture.Lens> lenses;
    private TextView status;
    private TextView invitation;
    private LinearLayout entry;
    private LinearLayout approval;
    private Spinner lensChoice;
    private Button approve;
    private Button deny;
    private Button stop;
    private Button freeze;
    private Button voiceToggle;
    private Button talk;
    private TextView voiceStatus;
    private SessionAudio audio;
    private long pendingMicrophone;
    private long playbackEpoch;
    private boolean permissionWasGranted;
    private EditText code;
    private Preview preview;

    @Override protected void attachBaseContext(Context base) {
        super.attachBaseContext(AppLanguage.wrap(base));
    }

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE | WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        MobileUi ui = new MobileUi(this);
        LinearLayout root = ui.vertical();
        root.setBackgroundColor(ui.page);
        ui.applySystemInsets(root, ui.page, ui.page);
        ScrollView scroll = new ScrollView(this);
        LinearLayout body = ui.vertical();
        body.setPadding(ui.dp(16), ui.dp(8), ui.dp(16), ui.dp(16));
        scroll.addView(body);
        root.addView(scroll, new LinearLayout.LayoutParams(-1, 0, 1));
        TextView title = ui.text(getString(R.string.session_assist_camera), 22, ui.text, true);
        title.setAccessibilityHeading(true);
        body.addView(title);
        status = ui.text(getString(R.string.field_camera_intro), 16, ui.text, false);
        status.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        body.addView(status);
        invitation = ui.text("", 19, ui.text, true);
        invitation.setVisibility(View.GONE);
        body.addView(invitation);

        entry = ui.vertical();
        body.addView(entry);
        code = ui.input(getString(R.string.field_camera_code), "", InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_CAP_CHARACTERS
                | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        code.setSingleLine(true);
        code.setSaveEnabled(false);
        code.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        entry.addView(code);
        Button enter = ui.button(getString(R.string.field_camera_use), true);
        enter.setOnClickListener(v -> start(code.getText().toString()));
        entry.addView(enter);
        Button scan = ui.button(getString(R.string.field_camera_scan), false);
        scan.setOnClickListener(v -> startActivityForResult(new Intent(this, QrScannerActivity.class)
                .putExtra(QrScannerActivity.EXTRA_FIELD_ASSISTANCE, true), SCAN));
        entry.addView(scan);
        Button create = ui.button(getString(R.string.field_camera_create), false);
        create.setOnClickListener(v -> start(null));
        entry.addView(create);

        TextView label = ui.text(getString(R.string.field_camera_lens), 15, ui.text, true);
        body.addView(label);
        lensChoice = new Spinner(this);
        lensChoice.setId(View.generateViewId());
        lensChoice.setSaveEnabled(false);
        lensChoice.setMinimumHeight(ui.dp(48));
        label.setLabelFor(lensChoice.getId());
        body.addView(lensChoice);
        try {
            lenses = FieldCameraCapture.lenses(getSystemService(CameraManager.class));
        } catch (CameraAccessException error) {
            lenses = List.of();
        }
        List<String> lensLabels = new ArrayList<>();
        for (int i = 0; i < lenses.size(); i++) lensLabels.add(getString(R.string.field_camera_lens_number, i + 1));
        ArrayAdapter<String> options = new ArrayAdapter<>(this, android.R.layout.simple_spinner_item, lensLabels);
        options.setDropDownViewResource(android.R.layout.simple_spinner_dropdown_item);
        lensChoice.setAdapter(options);
        lensChoice.setOnItemSelectedListener(new AdapterView.OnItemSelectedListener() {
            @Override public void onItemSelected(AdapterView<?> parent, View view, int position, long id) {
                if (admitted && !lenses.get(position).equals(activeLens)) changeLens();
            }
            @Override public void onNothingSelected(AdapterView<?> parent) {}
        });
        if (lenses.isEmpty()) {
            status.setText(getString(R.string.field_camera_missing));
            enter.setEnabled(false);
            scan.setEnabled(false);
            create.setEnabled(false);
        }

        approval = ui.vertical();
        approval.setVisibility(View.GONE);
        body.addView(approval);
        approve = ui.button(getString(R.string.field_camera_approve), true);
        approve.setOnClickListener(v -> requestConsent());
        approval.addView(approve);
        deny = ui.button(getString(R.string.field_camera_deny), false);
        deny.setOnClickListener(v -> decide(false, technician));
        approval.addView(deny);

        preview = new Preview();
        preview.setContentDescription(getString(R.string.field_camera_preview));
        preview.setVisibility(View.GONE);
        body.addView(preview, new LinearLayout.LayoutParams(-1, ui.dp(260)));
        freeze = ui.button(getString(R.string.field_camera_freeze), false);
        freeze.setVisibility(View.GONE);
        freeze.setOnClickListener(v -> resetStream(!frozen));
        body.addView(freeze);
        audio = new SessionAudio(this, () -> handle, null,
                active -> talk.setText(active ? getString(R.string.field_camera_talking) : getString(R.string.session_talk_hold)),
                () -> disableVoice(getString(R.string.field_camera_focus)), true);
        voiceToggle = ui.button(getString(R.string.field_camera_voice_on), false);
        voiceToggle.setVisibility(View.GONE);
        voiceToggle.setOnClickListener(v -> {
            if (audio.isListening()) {
                disableVoice("");
            } else if (audio.setListening(true)) {
                permissionWasGranted = microphoneAllowed();
                voiceStatus.setText("");
                updateVoice();
            } else {
                voiceStatus.setText(getString(R.string.field_camera_audio_unavailable));
            }
        });
        body.addView(voiceToggle);
        talk = ui.button(getString(R.string.session_talk_hold), false);
        talk.setVisibility(View.GONE);
        talk.setOnTouchListener((v, event) -> {
            switch (event.getActionMasked()) {
                case MotionEvent.ACTION_DOWN -> {
                    v.getParent().requestDisallowInterceptTouchEvent(true);
                    v.setPressed(true);
                    beginTalk();
                }
                case MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL, MotionEvent.ACTION_POINTER_DOWN -> {
                    v.setPressed(false);
                    audio.stopTalking();
                }
                case MotionEvent.ACTION_MOVE -> {
                    if (event.getX() < 0 || event.getY() < 0
                            || event.getX() >= v.getWidth() || event.getY() >= v.getHeight()) {
                        v.setPressed(false);
                        audio.stopTalking();
                    }
                }
            }
            return true;
        });
        talk.setOnKeyListener((v, key, event) -> {
            if (key != KeyEvent.KEYCODE_SPACE && key != KeyEvent.KEYCODE_ENTER && key != KeyEvent.KEYCODE_DPAD_CENTER)
                return false;
            if (event.getAction() == KeyEvent.ACTION_DOWN && event.getRepeatCount() == 0) beginTalk();
            if (event.getAction() == KeyEvent.ACTION_UP) audio.stopTalking();
            return true;
        });
        talk.setOnFocusChangeListener((v, focused) -> { if (!focused) audio.stopTalking(); });
        body.addView(talk);
        voiceStatus = ui.text("", 14, ui.text, false);
        voiceStatus.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        body.addView(voiceStatus);
        stop = ui.button(getString(R.string.session_close), false);
        stop.setOnClickListener(v -> {
            if (handle == 0) finish();
            else stop(getString(R.string.field_camera_stopped));
        });
        LinearLayout.LayoutParams stopLayout = new LinearLayout.LayoutParams(-1, -2);
        stopLayout.setMargins(ui.dp(16), ui.dp(8), ui.dp(16), ui.dp(8));
        root.addView(stop, stopLayout);
        setContentView(root);
    }

    private void start(String input) {
        if (handle != 0 || lenses.isEmpty()) return;
        String normalized = input == null ? "" : input.trim().toUpperCase(Locale.ROOT);
        if (input != null && !normalized.matches("[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{16}")) {
            status.setText(getString(R.string.field_camera_invalid));
            return;
        }
        handle = NativeBridge.fieldCameraStart(normalized);
        if (handle == 0) {
            status.setText(getString(R.string.field_camera_login));
            return;
        }
        getSystemService(InputMethodManager.class).hideSoftInputFromWindow(code.getWindowToken(), 0);
        code.setText("");
        entry.setVisibility(View.GONE);
        status.setText(getString(R.string.field_camera_contact));
        stop.setText(getString(R.string.field_camera_stop));
        main.post(pollTask);
    }

    @Override protected void onActivityResult(int request, int result, Intent data) {
        super.onActivityResult(request, result, data);
        if (request == SCAN && result == RESULT_OK && data != null) {
            String value = data.getStringExtra(QrScannerActivity.EXTRA_CODE);
            if (value != null) start(value);
        }
    }

    private void requestConsent() {
        if (technician == null || pendingConsent != null) return;
        if (cameraAllowed()) {
            decide(true, technician);
        } else {
            pendingConsent = technician;
            approve.setEnabled(false);
            deny.setEnabled(false);
            requestPermissions(new String[] {Manifest.permission.CAMERA}, CAMERA_PERMISSION);
        }
    }

    @Override public void onRequestPermissionsResult(int request, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(request, permissions, results);
        if (request == MICROPHONE_PERMISSION) {
            boolean current = pendingMicrophone != 0 && pendingMicrophone == handle;
            pendingMicrophone = 0;
            if (current && audio.isListening()) {
                permissionWasGranted = microphoneAllowed();
                if (permissionWasGranted) voiceStatus.setText(getString(R.string.field_camera_mic_granted));
                else disableVoice(getString(R.string.field_camera_mic_denied));
            }
            return;
        }
        if (request != CAMERA_PERMISSION || pendingConsent == null || handle == 0) return;
        String shown = pendingConsent;
        pendingConsent = null;
        if (!cameraAllowed()) {
            stop(getString(R.string.field_camera_denied));
        } else if (!shown.equals(technician)) {
            stop(getString(R.string.field_camera_changed));
        } else {
            decide(true, shown);
        }
    }

    private void decide(boolean allow, String shown) {
        if (shown == null || !NativeBridge.fieldCameraDecision(handle, allow, shown)) {
            stop(getString(R.string.field_camera_ended));
            return;
        }
        technician = null;
        approval.setVisibility(View.GONE);
        status.setText(allow ? getString(R.string.field_camera_connecting) : getString(R.string.field_camera_declining));
    }

    private boolean cameraAllowed() {
        return checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED;
    }

    private boolean microphoneAllowed() {
        return checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED;
    }

    private void beginTalk() {
        if (!admitted || !audio.isListening() || !hasWindowFocus() || pendingMicrophone != 0) return;
        if (!microphoneAllowed()) {
            pendingMicrophone = handle;
            requestPermissions(new String[] {Manifest.permission.RECORD_AUDIO}, MICROPHONE_PERMISSION);
        } else if (!audio.startTalking(0)) {
            voiceStatus.setText(getString(R.string.field_camera_retry_voice));
        } else {
            permissionWasGranted = true;
            voiceStatus.setText("");
        }
    }

    private void disableVoice(String status) {
        audio.suspend();
        playbackEpoch = 0;
        permissionWasGranted = false;
        voiceStatus.setText(status);
        updateVoice();
    }

    private void updateVoice() {
        boolean enabled = audio.isListening();
        voiceToggle.setText(enabled ? getString(R.string.field_camera_voice_off) : getString(R.string.field_camera_voice_on));
        talk.setVisibility(enabled ? View.VISIBLE : View.GONE);
        if (!enabled) talk.setPressed(false);
    }

    @Override public void onWindowFocusChanged(boolean focused) {
        super.onWindowFocusChanged(focused);
        if (!focused && audio != null) {
            audio.stopTalking();
            if (talk != null) talk.setPressed(false);
        }
    }

    private void poll() {
        if (handle == 0) return;
        if (admitted && (!cameraAllowed() || SystemClock.elapsedRealtime() - lastSample > 4000)) {
            stop(getString(R.string.field_camera_lost));
            return;
        }
        try {
            JSONArray events = new JSONArray(NativeBridge.fieldCameraPoll(handle));
            for (int i = 0; i < events.length(); i++) {
                JSONObject event = events.getJSONObject(i);
                switch (event.getString("event")) {
                    case "waiting" -> {
                        status.setText(getString(R.string.field_camera_waiting));
                        String displayCode = event.getString("code");
                        invitation.setText(getString(R.string.field_camera_invitation, displayCode));
                        invitation.setVisibility(View.VISIBLE);
                    }
                    case "confirm" -> {
                        technician = event.getString("technician");
                        String displayName = technician.replaceAll("[\\p{Cc}\\p{Cf}]", " ");
                        status.setText(getString(R.string.field_camera_identity, displayName));
                        approval.setVisibility(View.VISIBLE);
                        approve.setEnabled(pendingConsent == null);
                        deny.setEnabled(pendingConsent == null);
                        invitation.setVisibility(View.GONE);
                    }
                    case "connecting" -> status.setText(getString(R.string.field_camera_encrypting));
                    case "admitted" -> {
                        admitted = true;
                        voiceToggle.setVisibility(event.optBoolean("voice") ? View.VISIBLE : View.GONE);
                        status.setText(getString(R.string.field_camera_starting));
                        preview.setVisibility(View.VISIBLE);
                        freeze.setVisibility(View.VISIBLE);
                        freeze.setEnabled(false);
                        openLens();
                    }
                    case "ready" -> ready = !resetting;
                    case "reset" -> {
                        frozen = event.getBoolean("frozen");
                        resetting = false;
                        updateFreeze();
                        preview.describe();
                    }
                    case "mark" -> {
                        if (frozen && !resetting) preview.addMarks(event.getJSONArray("points"));
                    }
                    case "clear" -> preview.clearMarks();
                    case "ended" -> {
                        stop(event.getString("message"));
                        return;
                    }
                }
            }
        } catch (JSONException error) {
            stop(getString(R.string.field_camera_invalid_response));
            return;
        }
        if (audio.isListening()) {
            if (permissionWasGranted && !microphoneAllowed()) {
                disableVoice(getString(R.string.field_camera_mic_revoked));
            } else {
                long epoch = NativeBridge.fieldCameraVoiceEpoch(handle);
                if (playbackEpoch != epoch) {
                    playbackEpoch = epoch;
                    audio.voiceEpoch(epoch);
                }
            }
        }
        if (admitted && !frozen && !resetting && activeRotation != displayDegrees()) changeLens();
        main.postDelayed(pollTask, 50);
    }

    private void openLens() {
        if (capture != null) capture.close();
        activeLens = lenses.get(lensChoice.getSelectedItemPosition());
        activeRotation = displayDegrees();
        lastSample = SystemClock.elapsedRealtime();
        capture = new FieldCameraCapture(getSystemService(CameraManager.class), activeLens, activeRotation, main,
                this::publishFrame, () -> stop(getString(R.string.field_camera_lost)));
    }

    private int displayDegrees() {
        return switch (getDisplay().getRotation()) {
            case Surface.ROTATION_90 -> 90;
            case Surface.ROTATION_180 -> 180;
            case Surface.ROTATION_270 -> 270;
            default -> 0;
        };
    }

    private void publishFrame(FieldCameraCapture.Frame frame) {
        lastSample = SystemClock.elapsedRealtime();
        if (!cameraAllowed()) {
            stop(getString(R.string.field_camera_lost));
        } else if (admitted && ready && !frozen && !resetting) {
            ready = false;
            if (!NativeBridge.fieldCameraFrame(handle, frame.jpeg())) {
                stop(getString(R.string.field_camera_ended));
                return;
            }
            boolean first = preview.frame == null;
            preview.setFrame(frame.image());
            if (first) {
                status.setText(getString(R.string.field_camera_live));
                updateFreeze();
            }
        }
    }

    private void changeLens() {
        if (resetStream(false)) openLens();
    }

    private boolean resetStream(boolean freezeFrame) {
        if (handle == 0) return false;
        if (!NativeBridge.fieldCameraReset(handle, freezeFrame)) {
            stop(getString(R.string.field_camera_ended));
            return false;
        }
        resetting = true;
        ready = false;
        freeze.setEnabled(false);
        lensChoice.setEnabled(false);
        preview.clearMarks();
        if (!freezeFrame) {
            preview.setFrame(null);
            status.setText(getString(R.string.field_camera_next_frame));
        } else {
            status.setText(getString(R.string.field_camera_frozen));
        }
        return true;
    }

    private void updateFreeze() {
        freeze.setText(frozen ? getString(R.string.field_camera_resume) : getString(R.string.field_camera_freeze));
        freeze.setEnabled(!resetting && preview.frame != null);
        lensChoice.setEnabled(!resetting);
    }

    private void stop(String reason) {
        if (handle == 0) return;
        disableVoice("");
        pendingMicrophone = 0;
        voiceToggle.setVisibility(View.GONE);
        if (capture != null) capture.close();
        capture = null;
        NativeBridge.fieldCameraStop(handle);
        handle = 0;
        admitted = frozen = ready = resetting = false;
        technician = pendingConsent = null;
        main.removeCallbacks(pollTask);
        preview.setFrame(null);
        preview.clearMarks();
        preview.setVisibility(View.GONE);
        freeze.setVisibility(View.GONE);
        invitation.setText("");
        invitation.setVisibility(View.GONE);
        approval.setVisibility(View.GONE);
        entry.setVisibility(View.VISIBLE);
        lensChoice.setEnabled(true);
        stop.setText(getString(R.string.session_close));
        status.setText(reason);
    }

    @Override protected void onPause() {
        audio.stopTalking();
        if (pendingConsent == null && pendingMicrophone == 0) stop(getString(R.string.field_camera_left));
        super.onPause();
    }

    @Override protected void onStop() {
        stop(getString(R.string.field_camera_left));
        super.onStop();
    }

    private final class Preview extends View {
        private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG | Paint.FILTER_BITMAP_FLAG);
        private final RectF area = new RectF();
        private final List<android.graphics.PointF> marks = new ArrayList<>();
        private Bitmap frame;

        Preview() {
            super(FieldCameraActivity.this);
            setBackgroundColor(Color.BLACK);
        }

        void setFrame(Bitmap frame) {
            this.frame = frame;
            invalidate();
        }

        void addMarks(JSONArray points) throws JSONException {
            for (int i = 0; i < points.length(); i++) {
                JSONObject point = points.getJSONObject(i);
                marks.add(new android.graphics.PointF(point.getInt("x") / 10000f, point.getInt("y") / 10000f));
            }
            describe();
            invalidate();
        }

        void clearMarks() {
            marks.clear();
            describe();
            invalidate();
        }

        void describe() {
            setContentDescription(frozen && !resetting ? getString(R.string.field_camera_marks, marks.size()) : getString(R.string.field_camera_preview));
        }

        @Override protected void onDraw(Canvas canvas) {
            if (frame == null) return;
            float scale = Math.min((float) getWidth() / frame.getWidth(), (float) getHeight() / frame.getHeight());
            float width = scale * frame.getWidth();
            float height = scale * frame.getHeight();
            area.set((getWidth() - width) / 2, (getHeight() - height) / 2,
                    (getWidth() + width) / 2, (getHeight() + height) / 2);
            canvas.drawBitmap(frame, null, area, paint);
            canvas.save();
            canvas.clipRect(area);
            float radius = 7 * getResources().getDisplayMetrics().density;
            for (android.graphics.PointF mark : marks) {
                float x = area.left + mark.x * width;
                float y = area.top + mark.y * height;
                paint.setColor(Color.WHITE);
                canvas.drawCircle(x, y, radius, paint);
                paint.setColor(0xffffb020);
                canvas.drawCircle(x, y, radius * 0.7f, paint);
            }
            canvas.restore();
        }
    }
}
