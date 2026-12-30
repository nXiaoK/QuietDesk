package local.quietdesk.mobile.session;

import android.app.Activity;
import android.content.Intent;
import android.graphics.Bitmap;
import android.net.Uri;
import android.os.Handler;
import android.os.SystemClock;
import android.provider.DocumentsContract;
import android.view.PixelCopy;
import android.widget.Toast;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.util.UUID;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.core.NativeBridge;

final class RemoteScreenshot {
    private static final int CHANGED = R.string.remote_screenshot_changed;
    private static final int FAILED = R.string.remote_screenshot_failed;

    private final Activity activity;
    private final Handler handler;
    private final int requestCode;
    private final Runnable refreshMenu;
    private volatile boolean foreground;
    private volatile Capture pending;
    private long folderSession;
    private Uri selectedFolder;

    private static final class Capture {
        final long handle, token;
        final VideoSurfaceDecoder.Presented frame;
        final Uri directory;

        Capture(long handle, long token, VideoSurfaceDecoder.Presented frame, Uri directory) {
            this.handle = handle;
            this.token = token;
            this.frame = frame;
            this.directory = directory;
        }

        boolean authorized() {
            return token == token(handle, frame);
        }
    }

    RemoteScreenshot(Activity activity, Handler handler, int requestCode, Runnable refreshMenu) {
        this.activity = activity;
        this.handler = handler;
        this.requestCode = requestCode;
        this.refreshMenu = refreshMenu;
    }

    int actionTitle(long handle) {
        return selectedFolder != null && folderSession == handle
                ? R.string.remote_screenshot_save_current : R.string.save_remote_screenshot;
    }

    private static long token(long handle, VideoSurfaceDecoder.Presented frame) {
        if (frame == null || frame.stream() == null) return 0;
        var stream = frame.stream();
        return NativeBridge.viewerScreenshotToken(handle, stream.sessionID().getMostSignificantBits(),
                stream.sessionID().getLeastSignificantBits(), stream.transportEpoch(), stream.codecEpoch(),
                frame.width(), frame.height());
    }

    void begin(long handle, VideoSurfaceDecoder decoder) {
        if (pending != null) return;
        var frame = decoder == null ? null : decoder.screenshotFrame();
        long token = token(handle, frame);
        if (!foreground || token == 0) {
            message(R.string.remote_screenshot_unavailable);
            return;
        }
        if (selectedFolder == null || folderSession != handle) {
            selectedFolder = null;
            folderSession = handle;
            Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).addFlags(Intent.FLAG_ACTIVITY_NO_USER_ACTION);
            try {
                activity.startActivityForResult(intent, requestCode);
            } catch (RuntimeException failure) {
                folderSession = 0;
                message(FAILED);
            }
            return;
        }
        Capture capture = new Capture(handle, token, frame, selectedFolder);
        selectedFolder = null;
        folderSession = 0;
        pending = capture;
        refreshMenu.run();
        try {
            Bitmap bitmap = Bitmap.createBitmap(frame.width(), frame.height(), Bitmap.Config.ARGB_8888);
            copy(decoder, capture, bitmap, SystemClock.uptimeMillis() + 750);
        } catch (IllegalArgumentException | OutOfMemoryError failure) {
            finish(capture, FAILED);
        }
    }

    private void copy(VideoSurfaceDecoder decoder, Capture capture, Bitmap bitmap, long deadline) {
        if (!current(capture) || SystemClock.uptimeMillis() >= deadline) {
            bitmap.recycle();
            finish(capture, CHANGED);
            return;
        }
        try {
            if (decoder.copyPresented(capture.frame, bitmap, handler, result -> {
                if (result == PixelCopy.SUCCESS && current(capture)) {
                    encode(capture, bitmap);
                } else if (result == PixelCopy.ERROR_SOURCE_NO_DATA) {
                    copy(decoder, capture, bitmap, deadline);
                } else {
                    bitmap.recycle();
                    finish(capture, result == PixelCopy.SUCCESS ? CHANGED : FAILED);
                }
            })) return;
            handler.postDelayed(() -> copy(decoder, capture, bitmap, deadline), 8);
        } catch (RuntimeException failure) {
            bitmap.recycle();
            finish(capture, FAILED);
        }
    }

    private void encode(Capture capture, Bitmap bitmap) {
        new Thread(() -> {
            byte[] png = null;
            try {
                var output = new ByteArrayOutputStream();
                if (bitmap.compress(Bitmap.CompressFormat.PNG, 100, output)) png = output.toByteArray();
            } catch (RuntimeException | OutOfMemoryError ignored) {
            } finally {
                bitmap.recycle();
            }
            int result = png == null ? FAILED : write(capture, png);
            handler.post(() -> finish(capture, result));
        }, "quietdesk-screenshot-write").start();
    }

    void pickerResult(long handle, int resultCode, Intent data) {
        if (folderSession != handle || handle == 0 || resultCode != Activity.RESULT_OK
                || data == null || data.getData() == null) {
            invalidate();
            return;
        }
        Uri tree = data.getData();
        if (!DocumentsContract.isTreeUri(tree) || !"content".equals(tree.getScheme())) {
            invalidate();
            message(FAILED);
            return;
        }
        selectedFolder = tree;
        refreshMenu.run();
        message(R.string.remote_screenshot_folder_ready);
    }

    void foreground(boolean value) {
        foreground = value;
        if (!value) pending = null;
    }

    void invalidate() {
        pending = null;
        folderSession = 0;
        if (selectedFolder != null) {
            selectedFolder = null;
            refreshMenu.run();
        }
    }

    void scopeChanged() {
        Capture capture = pending;
        if (capture != null && !capture.authorized()) finish(capture, CHANGED);
    }

    private boolean current(Capture capture) {
        return pending == capture && foreground && capture.authorized();
    }

    private int write(Capture capture, byte[] png) {
        if (!current(capture)) return CHANGED;
        var resolver = activity.getContentResolver();
        Uri created = null;
        boolean complete = false;
        try {
            Uri parent = DocumentsContract.buildDocumentUriUsingTree(capture.directory,
                    DocumentsContract.getTreeDocumentId(capture.directory));
            created = DocumentsContract.createDocument(resolver, parent, "image/png",
                    "QuietDesk-" + UUID.randomUUID() + ".png");
            if (created == null) return FAILED;
            if (!current(capture)) return CHANGED;
            try (OutputStream output = resolver.openOutputStream(created, "w")) {
                if (output == null) throw new IOException("No document output");
                for (int offset = 0; offset < png.length; offset += 65_536) {
                    if (!current(capture)) return CHANGED;
                    output.write(png, offset, Math.min(65_536, png.length - offset));
                }
            }
            complete = current(capture);
            return complete ? R.string.remote_screenshot_saved : CHANGED;
        } catch (IOException | RuntimeException failure) {
            return FAILED;
        } finally {
            if (!complete && created != null) {
                try {
                    DocumentsContract.deleteDocument(resolver, created);
                } catch (IOException | RuntimeException ignored) {
                    // A disconnected document provider can leave the newly created file incomplete.
                }
            }
        }
    }

    private void finish(Capture capture, int text) {
        if (pending != capture) return;
        pending = null;
        message(text);
    }

    private void message(int text) {
        if (!activity.isFinishing() && !activity.isDestroyed()) {
            Toast.makeText(activity, text, Toast.LENGTH_SHORT).show();
        }
    }
}
