package local.quietdesk.mobile.session;

import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.ImageFormat;
import android.graphics.Matrix;
import android.graphics.Rect;
import android.graphics.YuvImage;
import android.hardware.camera2.CameraAccessException;
import android.hardware.camera2.CameraCaptureSession;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraDevice;
import android.hardware.camera2.CameraManager;
import android.hardware.camera2.CaptureRequest;
import android.hardware.camera2.params.OutputConfiguration;
import android.hardware.camera2.params.SessionConfiguration;
import android.media.Image;
import android.media.ImageReader;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.SystemClock;
import android.util.Size;
import java.io.ByteArrayOutputStream;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.function.Consumer;

final class FieldCameraCapture {
    record Lens(String id, String physicalId, int orientation, Size size) {}
    record Frame(byte[] jpeg, Bitmap image) {}

    static List<Lens> lenses(CameraManager manager) throws CameraAccessException {
        List<Lens> result = new ArrayList<>();
        for (String id : manager.getCameraIdList()) {
            CameraCharacteristics camera = manager.getCameraCharacteristics(id);
            if (!Integer.valueOf(CameraCharacteristics.LENS_FACING_BACK)
                    .equals(camera.get(CameraCharacteristics.LENS_FACING))) continue;
            Lens logical = lens(id, null, camera);
            if (logical == null) continue;
            result.add(logical);
            for (String physicalId : new java.util.TreeSet<>(camera.getPhysicalCameraIds())) {
                CameraCharacteristics physical = manager.getCameraCharacteristics(physicalId);
                Lens physicalLens = lens(id, physicalId, physical);
                if (physicalLens != null) result.add(physicalLens);
            }
        }
        return result;
    }

    private static Lens lens(String id, String physicalId, CameraCharacteristics camera) {
        var configuration = camera.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
        Integer orientation = camera.get(CameraCharacteristics.SENSOR_ORIENTATION);
        Size[] sizes = configuration == null ? null : configuration.getOutputSizes(ImageFormat.YUV_420_888);
        if (orientation == null || sizes == null) return null;
        Size selected = java.util.Arrays.stream(sizes)
                .filter(size -> size.getWidth() <= 640 && size.getHeight() <= 640)
                .max(Comparator.comparingInt(size -> size.getWidth() * size.getHeight()))
                .orElse(null);
        return selected == null ? null : new Lens(id, physicalId, orientation, selected);
    }

    private final HandlerThread thread = new HandlerThread("quietdesk-field-camera");
    private final Handler worker;
    private final Handler main;
    private final Consumer<Frame> deliver;
    private final Runnable unavailable;
    private final int rotation;
    private final AtomicBoolean deliveryPending = new AtomicBoolean();
    private CameraDevice camera;
    private ImageReader reader;
    private volatile boolean closed;
    private long lastSample;
    private long unusableSince;

    FieldCameraCapture(CameraManager manager, Lens lens, int displayDegrees, Handler main,
                       Consumer<Frame> deliver, Runnable unavailable) {
        this.main = main;
        this.deliver = deliver;
        this.unavailable = unavailable;
        rotation = Math.floorMod(lens.orientation() - displayDegrees, 360);
        thread.start();
        worker = new Handler(thread.getLooper());
        worker.post(() -> open(manager, lens));
    }

    private void open(CameraManager manager, Lens lens) {
        if (closed) return;
        try {
            reader = ImageReader.newInstance(lens.size().getWidth(), lens.size().getHeight(), ImageFormat.YUV_420_888, 2);
            reader.setOnImageAvailableListener(this::sample, worker);
            manager.openCamera(lens.id(), this::dispatchCameraCallback, new CameraDevice.StateCallback() {
                @Override public void onOpened(CameraDevice device) {
                    if (closed) { device.close(); return; }
                    camera = device;
                    configure(device, lens.physicalId());
                }
                @Override public void onDisconnected(CameraDevice device) { device.close(); fail(); }
                @Override public void onError(CameraDevice device, int error) { device.close(); fail(); }
            });
        } catch (CameraAccessException | IllegalArgumentException | SecurityException error) {
            fail();
        }
    }

    private void configure(CameraDevice device, String physicalId) {
        try {
            CaptureRequest.Builder request = device.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW);
            request.addTarget(reader.getSurface());
            OutputConfiguration output = new OutputConfiguration(reader.getSurface());
            if (physicalId != null) output.setPhysicalCameraId(physicalId);
            device.createCaptureSession(new SessionConfiguration(SessionConfiguration.SESSION_REGULAR,
                    List.of(output), this::dispatchCameraCallback,
                    new CameraCaptureSession.StateCallback() {
                        @Override public void onConfigured(CameraCaptureSession session) {
                            if (closed) { session.close(); return; }
                            try {
                                session.setRepeatingRequest(request.build(), null, worker);
                            } catch (CameraAccessException | IllegalStateException error) {
                                fail();
                            }
                        }
                        @Override public void onConfigureFailed(CameraCaptureSession session) { fail(); }
                    }));
        } catch (CameraAccessException | IllegalStateException | IllegalArgumentException error) {
            fail();
        }
    }

    private void sample(ImageReader source) {
        if (closed) return;
        try (Image image = source.acquireLatestImage()) {
            long now = SystemClock.elapsedRealtime();
            if (image == null || now - lastSample < 200) return;
            lastSample = now;
            Frame frame = encode(image, rotation);
            if (frame == null) {
                if (unusableSince == 0) unusableSince = now;
                else if (now - unusableSince >= 400) fail();
                return;
            }
            unusableSince = 0;
            if (deliveryPending.compareAndSet(false, true)) {
                main.post(() -> {
                    deliveryPending.set(false);
                    if (!closed) deliver.accept(frame);
                });
            }
        } catch (IllegalStateException error) {
            fail();
        }
    }

    private static Frame encode(Image image, int rotation) {
        int width = image.getWidth();
        int height = image.getHeight();
        byte[] nv21 = new byte[width * height * 3 / 2];
        Image.Plane[] planes = image.getPlanes();
        copyPlane(planes[0], width, height, nv21, 0, 1);
        copyPlane(planes[2], width / 2, height / 2, nv21, width * height, 2);
        copyPlane(planes[1], width / 2, height / 2, nv21, width * height + 1, 2);
        // Android's camera privacy switch can substitute a uniform black frame, even while frozen.
        if (blank(nv21, width * height)) return null;
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        if (!new YuvImage(nv21, ImageFormat.NV21, width, height, null)
                .compressToJpeg(new Rect(0, 0, width, height), rotation == 0 ? 55 : 85, bytes)) return null;
        byte[] jpeg = bytes.toByteArray();
        Bitmap bitmap = BitmapFactory.decodeByteArray(jpeg, 0, jpeg.length);
        if (bitmap == null) return null;
        if (rotation != 0) {
            Matrix transform = new Matrix();
            transform.postRotate(rotation);
            bitmap = Bitmap.createBitmap(bitmap, 0, 0, width, height, transform, true);
        }
        if (rotation != 0 || jpeg.length > 96 * 1024) {
            bytes.reset();
            if (!bitmap.compress(Bitmap.CompressFormat.JPEG, 50, bytes)) return null;
            if (bytes.size() > 96 * 1024) {
                bytes.reset();
                if (!bitmap.compress(Bitmap.CompressFormat.JPEG, 30, bytes)) return null;
            }
            jpeg = bytes.toByteArray();
            bitmap = BitmapFactory.decodeByteArray(jpeg, 0, jpeg.length);
        }
        if (bitmap == null || jpeg.length > 96 * 1024) return null;
        return new Frame(jpeg, bitmap);
    }

    private static boolean blank(byte[] nv21, int lumaSize) {
        int luma = nv21[0] & 255;
        if (luma > 16) return false;
        for (int i = 1; i < lumaSize; i++) {
            if ((nv21[i] & 255) != luma) return false;
        }
        int chroma = nv21[lumaSize] & 255;
        if (chroma != 128 && chroma != 0) return false;
        for (int i = lumaSize + 1; i < nv21.length; i++) {
            if ((nv21[i] & 255) != chroma) return false;
        }
        return true;
    }

    private static void copyPlane(Image.Plane plane, int width, int height, byte[] output, int offset, int step) {
        ByteBuffer source = plane.getBuffer();
        for (int y = 0; y < height; y++) {
            int row = source.position() + y * plane.getRowStride();
            for (int x = 0; x < width; x++) {
                output[offset] = source.get(row + x * plane.getPixelStride());
                offset += step;
            }
        }
    }

    private void dispatchCameraCallback(Runnable callback) {
        // A late open still needs to close its device after the capture worker has shut down.
        if (!worker.post(callback)) main.post(callback);
    }

    private void fail() {
        main.post(() -> { if (!closed) unavailable.run(); });
    }

    void close() {
        closed = true;
        worker.post(() -> {
            if (camera != null) camera.close();
            if (reader != null) reader.close();
            thread.quitSafely();
        });
    }
}
