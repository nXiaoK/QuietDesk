package local.quietdesk.mobile.qr;

import android.Manifest;
import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.ImageFormat;
import android.graphics.SurfaceTexture;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraCaptureSession;
import android.hardware.camera2.CameraDevice;
import android.hardware.camera2.CameraManager;
import android.hardware.camera2.CaptureRequest;
import android.media.Image;
import android.media.ImageReader;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.VibrationEffect;
import android.os.Vibrator;
import android.provider.Settings;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.Surface;
import android.view.TextureView;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.TextView;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.util.Arrays;
import java.util.Collections;
import java.util.concurrent.atomic.AtomicBoolean;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.storage.RelayCode;
import local.quietdesk.mobile.AppLanguage;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.MobileUi.Icon;
import local.quietdesk.mobile.account.AccountActivity;
import local.quietdesk.mobile.core.NativeBridge;
import org.json.JSONObject;

/**
 * Offline QR scanner using Android Camera2 YUV_420_888 Y-plane and gallery image import,
 * decoded locally via Rust `qr_decode` with zero Google Play Services or cloud dependencies.
 */
public final class QrScannerActivity extends Activity {
    public static final String EXTRA_ADDRESS = "address";
    public static final String EXTRA_PORT = "port";
    public static final String EXTRA_CODE = "code";
    public static final String EXTRA_INVITATION = "invitation";
    public static final String EXTRA_FIELD_ASSISTANCE = "field_assistance";
    public static final String EXTRA_RELAY_ONLY = "relay_only";
    public static final String EXTRA_RELAY = "offline_relay";
    public static final String EXTRA_LOGIN_ONLY = "login_only";
    public static final String EXTRA_ACCOUNT_LINK = "account_link";
    public static final int RESULT_MANUAL_ENTRY = RESULT_FIRST_USER;

    private static final int REQ_CAMERA = 1001;
    private static final int REQ_GALLERY = 1002;
    private static final int MATCH = ViewGroup.LayoutParams.MATCH_PARENT;
    private static final int WRAP = ViewGroup.LayoutParams.WRAP_CONTENT;

    private TextureView textureView;
    private TextView statusLabel;
    private Button cameraSettings;
    private boolean cameraPermissionRequested;
    private HandlerThread cameraThread;
    private Handler cameraHandler;
    private CameraDevice cameraDevice;
    private CameraCaptureSession captureSession;
    private ImageReader imageReader;
    private final AtomicBoolean delivered = new AtomicBoolean(false);
    private final AtomicBoolean decodingFrame = new AtomicBoolean(false);

    private static final int SCAN_BACKGROUND = 0xFF111623;
    private static final int SCAN_TEXT = 0xFFF2F5FF;
    private static final int SCAN_MUTED = 0xFFAEBBD2;
    @Override protected void attachBaseContext(android.content.Context base) {
        super.attachBaseContext(AppLanguage.wrap(base));
    }

    private boolean relayOnly() { return getIntent().getBooleanExtra(EXTRA_RELAY_ONLY, false); }

    private boolean loginOnly() { return getIntent().getBooleanExtra(EXTRA_LOGIN_ONLY, false); }

    private boolean fieldAssistance() { return getIntent().getBooleanExtra(EXTRA_FIELD_ASSISTANCE, false); }

    private String scanHint() {
        if (relayOnly()) return getString(R.string.relay_scan_hint);
        if (fieldAssistance()) return getString(R.string.qr_point_assist);
        return loginOnly() ? getString(R.string.qr_point_login) : getString(R.string.qr_source);
    }


    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        if (relayOnly()) getWindow().addFlags(android.view.WindowManager.LayoutParams.FLAG_SECURE);
        MobileUi ui = new MobileUi(this);
        LinearLayout root = ui.vertical();
        root.setBackgroundColor(SCAN_BACKGROUND);
        root.setPadding(dp(20), 0, dp(20), dp(16));

        LinearLayout header = ui.horizontal();
        header.setMinimumHeight(dp(54));
        ImageView back = ui.iconButton(Icon.BACK, getString(R.string.qr_back));
        back.setImageDrawable(ui.icon(Icon.BACK, 20, SCAN_TEXT));
        back.setOnClickListener(view -> finish());
        header.addView(back, new LinearLayout.LayoutParams(dp(48), dp(48)));
        header.addView(ui.text(relayOnly() ? getString(R.string.relay_scan) : loginOnly() ? getString(R.string.qr_signin) : getString(R.string.qr_connect), 17, SCAN_TEXT, true));
        root.addView(header, new LinearLayout.LayoutParams(MATCH, WRAP));

        TextView heading = ui.text(getString(relayOnly() ? R.string.qr_aim_relay : loginOnly() ? R.string.qr_aim_login :
                fieldAssistance() ? R.string.qr_aim_assist : R.string.qr_aim_connection), 26, SCAN_TEXT, true);
        heading.setAccessibilityHeading(true);
        addSpaced(root, heading, 12);
        if (!relayOnly() && !loginOnly() && !fieldAssistance()) addSpaced(root, ui.text(getString(R.string.qr_tip), 13, SCAN_MUTED, false), 6);

        FrameLayout preview = new FrameLayout(this);
        preview.setBackground(ui.background(0xFF172239, 20, 0xFF38455F));
        preview.setClipToOutline(true);
        LinearLayout.LayoutParams previewSize = new LinearLayout.LayoutParams(MATCH, 0, 1f);
        previewSize.topMargin = dp(16);
        root.addView(preview, previewSize);

        textureView = new TextureView(this);
        textureView.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        preview.addView(textureView, new FrameLayout.LayoutParams(MATCH, MATCH));

        View reticle = new View(this) {
            private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);

            @Override protected void onDraw(Canvas canvas) {
                float half = Math.min(getWidth(), getHeight()) * .34f;
                float length = Math.min(dp(26), half * .43f);
                paint.setColor(SCAN_TEXT);
                paint.setStrokeWidth(dp(2));
                paint.setStrokeCap(Paint.Cap.ROUND);
                canvas.save();
                canvas.translate(getWidth() / 2f, getHeight() / 2f);
                for (int corner = 0; corner < 4; corner++) {
                    canvas.drawLine(-half, -half + length, -half, -half, paint);
                    canvas.drawLine(-half, -half, -half + length, -half, paint);
                    canvas.rotate(90);
                }
                canvas.restore();
            }
        };
        reticle.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        preview.addView(reticle, new FrameLayout.LayoutParams(MATCH, MATCH));

        statusLabel = ui.text(scanHint(), 13, SCAN_MUTED, false);
        statusLabel.setGravity(Gravity.CENTER);
        statusLabel.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        addSpaced(root, statusLabel, 11);

        cameraSettings = secondaryButton(ui, getString(R.string.qr_settings));
        cameraSettings.setVisibility(View.GONE);
        cameraSettings.setOnClickListener(view -> startActivity(new Intent(
                Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:" + getPackageName()))));
        addSpaced(root, cameraSettings, 8);

        LinearLayout actions = ui.horizontal();
        Button gallery = ui.button(getString(R.string.qr_pick), true);
        gallery.setOnClickListener(view -> openGalleryPicker());
        LinearLayout.LayoutParams gallerySize = new LinearLayout.LayoutParams(0, WRAP, 1f);
        gallerySize.setMarginEnd(dp(8));
        actions.addView(gallery, gallerySize);
        Button manual = secondaryButton(ui, getString(R.string.qr_enter));
        manual.setOnClickListener(view -> {
            setResult(RESULT_MANUAL_ENTRY);
            finish();
        });
        actions.addView(manual, new LinearLayout.LayoutParams(0, WRAP, 1f));
        addSpaced(root, actions, 10);

        ui.applySystemInsets(root, SCAN_BACKGROUND, SCAN_BACKGROUND);
        setContentView(root);
    }

    private Button secondaryButton(MobileUi ui, String label) {
        Button button = ui.button(label, false);
        button.setTextColor(SCAN_TEXT);
        button.setBackground(ui.ripple(0xFF1D2637, 14, 0xFF38455F));
        return button;
    }

    private void addSpaced(LinearLayout parent, View view, int top) {
        LinearLayout.LayoutParams spacing = new LinearLayout.LayoutParams(MATCH, WRAP);
        spacing.topMargin = dp(top);
        parent.addView(view, spacing);
    }

    @Override
    protected void onResume() {
        super.onResume();
        startCameraThread();
        if (textureView.isAvailable()) {
            ensurePermissionAndOpenCamera();
        } else {
            textureView.setSurfaceTextureListener(new TextureView.SurfaceTextureListener() {
                @Override
                public void onSurfaceTextureAvailable(SurfaceTexture surface, int width, int height) {
                    ensurePermissionAndOpenCamera();
                }

                @Override
                public void onSurfaceTextureSizeChanged(SurfaceTexture surface, int width, int height) {}

                @Override
                public boolean onSurfaceTextureDestroyed(SurfaceTexture surface) {
                    return true;
                }

                @Override
                public void onSurfaceTextureUpdated(SurfaceTexture surface) {}
            });
        }
    }

    @Override
    protected void onPause() {
        closeCamera();
        stopCameraThread();
        super.onPause();
    }

    private void ensurePermissionAndOpenCamera() {
        if (checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            if (cameraSettings.getVisibility() == View.VISIBLE) statusLabel.setText(scanHint());
            cameraSettings.setVisibility(View.GONE);
            openBackCamera();
        } else if (!cameraPermissionRequested) {
            cameraPermissionRequested = true;
            requestPermissions(new String[] {Manifest.permission.CAMERA}, REQ_CAMERA);
        }
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        if (requestCode == REQ_CAMERA) {
            if (grantResults.length > 0 && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
                cameraSettings.setVisibility(View.GONE);
                openBackCamera();
            } else {
                cameraSettings.setVisibility(View.VISIBLE);
                statusLabel.setText(getString(R.string.qr_no_camera));
            }
        }
    }

    @SuppressWarnings("deprecation")
    private void openGalleryPicker() {
        Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT);
        intent.addCategory(Intent.CATEGORY_OPENABLE);
        intent.setType("image/*");
        startActivityForResult(intent, REQ_GALLERY);
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode == REQ_GALLERY && resultCode == RESULT_OK && data != null && data.getData() != null) {
            final Uri uri = data.getData();
            statusLabel.setText(getString(R.string.qr_reading));
            new Thread(() -> decodeGalleryUri(uri), "quietdesk-qr-gallery").start();
        }
    }

    private void decodeGalleryUri(Uri uri) {
        try {
            BitmapFactory.Options bounds = new BitmapFactory.Options();
            bounds.inJustDecodeBounds = true;
            try (InputStream in = getContentResolver().openInputStream(uri)) {
                BitmapFactory.decodeStream(in, null, bounds);
            }
            int sample = 1;
            int maxDim = Math.max(bounds.outWidth, bounds.outHeight);
            while (maxDim / sample > 1400) {
                sample *= 2;
            }
            BitmapFactory.Options decodeOpts = new BitmapFactory.Options();
            decodeOpts.inSampleSize = sample;
            decodeOpts.inPreferredConfig = Bitmap.Config.ARGB_8888;
            Bitmap bmp;
            try (InputStream in = getContentResolver().openInputStream(uri)) {
                bmp = BitmapFactory.decodeStream(in, null, decodeOpts);
            }
            if (bmp == null) {
                runOnUiThread(() -> statusLabel.setText(getString(R.string.qr_decode_error)));
                return;
            }
            int w = bmp.getWidth();
            int h = bmp.getHeight();
            int[] pixels = new int[w * h];
            bmp.getPixels(pixels, 0, w, 0, 0, w, h);
            bmp.recycle();

            byte[] yPlane = new byte[w * h];
            for (int i = 0; i < pixels.length; i++) {
                int c = pixels[i];
                int r = (c >> 16) & 0xFF;
                int g = (c >> 8) & 0xFF;
                int b = c & 0xFF;
                yPlane[i] = (byte) ((77 * r + 150 * g + 29 * b) >> 8);
            }

            if (!tryDeliverLuminance(yPlane, w, h, w)) {
                runOnUiThread(() -> statusLabel.setText(relayOnly() ? R.string.relay_bad_code : R.string.qr_bad_image));
            }
        } catch (Exception e) {
            runOnUiThread(() -> statusLabel.setText(getString(R.string.qr_read_error)));
        }
    }

    private void openBackCamera() {
        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            return;
        }
        CameraManager mgr = (CameraManager) getSystemService(Context.CAMERA_SERVICE);
        if (mgr == null) {
            statusLabel.setText(getString(R.string.qr_service_error));
            return;
        }
        try {
            String selectedId = null;
            for (String id : mgr.getCameraIdList()) {
                CameraCharacteristics chars = mgr.getCameraCharacteristics(id);
                Integer facing = chars.get(CameraCharacteristics.LENS_FACING);
                if (facing != null && facing == CameraCharacteristics.LENS_FACING_BACK) {
                    selectedId = id;
                    break;
                }
                if (selectedId == null) {
                    selectedId = id;
                }
            }
            if (selectedId == null) {
                statusLabel.setText(getString(R.string.qr_none));
                return;
            }

            imageReader = ImageReader.newInstance(640, 480, ImageFormat.YUV_420_888, 2);
            imageReader.setOnImageAvailableListener(this::onCameraImageAvailable, cameraHandler);

            mgr.openCamera(selectedId, new CameraDevice.StateCallback() {
                @Override
                public void onOpened(CameraDevice camera) {
                    cameraDevice = camera;
                    startPreviewSession(camera);
                }

                @Override
                public void onDisconnected(CameraDevice camera) {
                    camera.close();
                    cameraDevice = null;
                }

                @Override
                public void onError(CameraDevice camera, int error) {
                    camera.close();
                    cameraDevice = null;
                    runOnUiThread(() -> statusLabel.setText(getString(R.string.qr_camera_error, error)));
                }
            }, cameraHandler);
        } catch (Exception e) {
            statusLabel.setText(getString(R.string.qr_unavailable));
        }
    }

    @SuppressWarnings("deprecation")
    private void startPreviewSession(CameraDevice camera) {
        SurfaceTexture st = textureView.getSurfaceTexture();
        if (st == null || imageReader == null) {
            return;
        }
        st.setDefaultBufferSize(640, 480);
        Surface previewSurface = new Surface(st);
        Surface analysisSurface = imageReader.getSurface();
        try {
            final CaptureRequest.Builder builder = camera.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW);
            builder.addTarget(previewSurface);
            builder.addTarget(analysisSurface);
            builder.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE);

            camera.createCaptureSession(
                    Arrays.asList(previewSurface, analysisSurface),
                    new CameraCaptureSession.StateCallback() {
                        @Override
                        public void onConfigured(CameraCaptureSession session) {
                            if (cameraDevice == null) {
                                return;
                            }
                            captureSession = session;
                            try {
                                session.setRepeatingRequest(builder.build(), null, cameraHandler);
                            } catch (Exception ignored) {
                            }
                        }

                        @Override
                        public void onConfigureFailed(CameraCaptureSession session) {
                            runOnUiThread(() -> statusLabel.setText(getString(R.string.qr_preview_error)));
                        }
                    },
                    cameraHandler);
        } catch (Exception ignored) {
        }
    }

    private void onCameraImageAvailable(ImageReader reader) {
        Image image = reader.acquireLatestImage();
        if (image == null) {
            return;
        }
        try {
            if (delivered.get() || !decodingFrame.compareAndSet(false, true)) {
                return;
            }
            try {
                Image.Plane yPlane = image.getPlanes()[0];
                ByteBuffer buf = yPlane.getBuffer();
                int w = image.getWidth();
                int h = image.getHeight();
                int rowStride = yPlane.getRowStride();
                int pixelStride = yPlane.getPixelStride();

                byte[] luminance;
                int effectiveStride;
                if (pixelStride == 1) {
                    luminance = new byte[buf.remaining()];
                    buf.get(luminance);
                    effectiveStride = rowStride;
                } else {
                    luminance = new byte[w * h];
                    byte[] rowBuf = new byte[rowStride];
                    for (int y = 0; y < h; y++) {
                        buf.position(y * rowStride);
                        int toRead = Math.min(rowStride, buf.remaining());
                        buf.get(rowBuf, 0, toRead);
                        for (int x = 0; x < w; x++) {
                            luminance[y * w + x] = rowBuf[x * pixelStride];
                        }
                    }
                    effectiveStride = w;
                }
                tryDeliverLuminance(luminance, w, h, effectiveStride);
            } finally {
                decodingFrame.set(false);
            }
        } finally {
            image.close();
        }
    }

    private boolean tryDeliverLuminance(byte[] yPlane, int width, int height, int rowStride) {
        if (delivered.get()) {
            return true;
        }
        try {
            JSONObject qrRes = new JSONObject(NativeBridge.decodeQrLuminance(yPlane, width, height, rowStride));
            if (!qrRes.optBoolean("ok")) {
                return false;
            }
            String decodedText = qrRes.optString("text", "");
            if (relayOnly()) {
                if (RelayCode.parse(decodedText) == null) return false;
                if (!delivered.compareAndSet(false, true)) return true;
                runOnUiThread(() -> {
                    if (isFinishing() || isDestroyed()) return;
                    vibrateBrief();
                    setResult(RESULT_OK, new Intent().putExtra(EXTRA_RELAY, decodedText));
                    finish();
                });
                return true;
            }
            if (fieldAssistance()) {
                if (!decodedText.matches("quietdesk-assist:[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{16}")) return false;
                if (!delivered.compareAndSet(false, true)) return true;
                runOnUiThread(() -> {
                    vibrateBrief();
                    setResult(RESULT_OK, new Intent().putExtra(EXTRA_CODE, decodedText.substring("quietdesk-assist:".length())));
                    finish();
                });
                return true;
            }
            if (!AccountActivity.loginLinkOrigin(decodedText).isEmpty()) {
                if (!delivered.compareAndSet(false, true)) return true;
                runOnUiThread(() -> {
                    vibrateBrief();
                    setResult(RESULT_OK, new Intent().putExtra(EXTRA_ACCOUNT_LINK, decodedText));
                    finish();
                });
                return true;
            }
            if (loginOnly()) return false;
            JSONObject inv = new JSONObject(NativeBridge.parseInvitation(decodedText));
            if (!inv.optBoolean("ok")) {
                return false;
            }
            if (!delivered.compareAndSet(false, true)) {
                return true;
            }
            final String address = inv.getString("address");
            final int port = inv.getInt("port");
            final String code = inv.getString("code");
            final String fullText = inv.optString("text", decodedText);

            runOnUiThread(() -> {
                vibrateBrief();
                Intent result = new Intent();
                result.putExtra(EXTRA_ADDRESS, address);
                result.putExtra(EXTRA_PORT, port);
                result.putExtra(EXTRA_CODE, code);
                result.putExtra(EXTRA_INVITATION, fullText);
                setResult(RESULT_OK, result);
                finish();
            });
            return true;
        } catch (Exception ignored) {
            return false;
        }
    }

    @SuppressWarnings("deprecation")
    private void vibrateBrief() {
        try {
            Vibrator vib = (Vibrator) getSystemService(Context.VIBRATOR_SERVICE);
            if (vib != null && vib.hasVibrator()) {
                vib.vibrate(VibrationEffect.createOneShot(35, VibrationEffect.DEFAULT_AMPLITUDE));
            }
        } catch (Exception ignored) {
        }
    }

    private void closeCamera() {
        if (captureSession != null) {
            try {
                captureSession.close();
            } catch (Exception ignored) {
            }
            captureSession = null;
        }
        if (cameraDevice != null) {
            try {
                cameraDevice.close();
            } catch (Exception ignored) {
            }
            cameraDevice = null;
        }
        if (imageReader != null) {
            try {
                imageReader.close();
            } catch (Exception ignored) {
            }
            imageReader = null;
        }
    }

    private void startCameraThread() {
        cameraThread = new HandlerThread("quietdesk-camera2");
        cameraThread.start();
        cameraHandler = new Handler(cameraThread.getLooper());
    }

    private void stopCameraThread() {
        if (cameraThread != null) {
            cameraThread.quitSafely();
            try {
                cameraThread.join(500);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }
            cameraThread = null;
            cameraHandler = null;
        }
    }

    private int dp(int value) {
        return Math.round(TypedValue.applyDimension(
                TypedValue.COMPLEX_UNIT_DIP, value, getResources().getDisplayMetrics()));
    }
}
