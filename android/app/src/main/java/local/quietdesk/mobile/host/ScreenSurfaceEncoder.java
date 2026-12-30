package local.quietdesk.mobile.host;

import android.graphics.Color;
import android.hardware.display.DisplayManager;
import android.hardware.display.VirtualDisplay;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaFormat;
import android.media.projection.MediaProjection;
import android.os.Build;
import android.os.Bundle;
import android.os.PowerManager;
import android.os.SystemClock;
import android.view.Surface;
import java.nio.ByteBuffer;
import java.util.concurrent.atomic.AtomicBoolean;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.core.NativeBridge;

/**
 * Surface encoder fed directly by a MediaProjection VirtualDisplay.
 */
final class ScreenSurfaceEncoder {
    private static final long CREDIT_GRACE_MS = 50;
    private final MediaProjection projection;
    private final long hostHandle;
    private final int densityDpi;

    private volatile MediaCodec codec;
    private Surface inputSurface;
    private VirtualDisplay virtualDisplay;
    private Thread drainThread;
    private final AtomicBoolean running = new AtomicBoolean(false);
    private int currentWidth = 0;
    private int currentHeight = 0;
    private int currentFps = 0;
    private int currentMegabits;
    private long generation;
    private boolean currentAv1;
    private volatile boolean av1Failed;

    ScreenSurfaceEncoder(MediaProjection projection, long hostHandle, int densityDpi) {
        this.projection = projection;
        this.hostHandle = hostHandle;
        this.densityDpi = Math.max(120, densityDpi);
    }

    synchronized void prepareCapture(android.content.Context context, int width, int height) {
        virtualDisplay = projection.createVirtualDisplay(
                "QuietDeskHostDisplay", width, height, densityDpi,
                DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, null, null, null);
        if (virtualDisplay == null) throw new IllegalStateException(context.getString(R.string.host_capture_display_failed));
    }

    static boolean thermallyConstrained(PowerManager power) {
        return power != null && power.getCurrentThermalStatus() >= PowerManager.THERMAL_STATUS_SEVERE;
    }

    synchronized boolean configure(int width, int height, int fps, int megabits, long generation, boolean av1) throws Exception {
        try {
            configureEncoder(width, height, fps, megabits, generation, av1);
        } catch (Exception failure) {
            if (!av1) throw failure;
            configureEncoder(width, height, fps, megabits, generation, false);
        }
        return currentAv1;
    }

    synchronized void recoverAv1(PowerManager power) throws Exception {
        if (currentAv1 && (av1Failed || thermallyConstrained(power))) {
            configureEncoder(currentWidth, currentHeight, currentFps, currentMegabits, generation, false);
        }
    }

    private void configureEncoder(int width, int height, int fps, int megabits, long generation, boolean av1) throws Exception {
        int evenW = Math.max(240, (width / 2) * 2);
        int evenH = Math.max(240, (height / 2) * 2);
        int clampedFps = Math.max(15, Math.min(60, fps));
        int bitrateBps = Math.max(500_000, Math.min(25_000_000, megabits * 1_000_000));

        if (running.get() && codec != null && evenW == currentWidth && evenH == currentHeight
                && clampedFps == currentFps && generation == this.generation && av1 == currentAv1) {
            setBitrate(megabits);
            requestKeyFrame();
            return;
        }

        stopEncoderOnly();

        String mime = av1 ? MediaFormat.MIMETYPE_VIDEO_AV1 : MediaFormat.MIMETYPE_VIDEO_AVC;
        MediaFormat format = encoderFormat(mime, evenW, evenH, clampedFps, bitrateBps);
        MediaCodec encoder = MediaCodec.createEncoderByType(mime);
        this.codec = encoder;
        encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
        Surface surface = encoder.createInputSurface();
        this.inputSurface = surface;
        encoder.start();

        virtualDisplay.resize(evenW, evenH, densityDpi);
        virtualDisplay.setSurface(surface);

        this.currentWidth = evenW;
        this.currentHeight = evenH;
        this.currentFps = clampedFps;
        this.currentMegabits = megabits;
        this.generation = generation;
        this.currentAv1 = av1;
        this.av1Failed = false;
        this.running.set(true);

        Thread worker = new Thread(() -> drainLoop(encoder, generation, av1), "qd-host-video");
        worker.setDaemon(true);
        this.drainThread = worker;
        worker.start();
    }

    private static MediaFormat encoderFormat(String mime, int width, int height, int fps, int bitrate) {
        MediaFormat format = MediaFormat.createVideoFormat(mime, width, height);
        format.setInteger(
                MediaFormat.KEY_COLOR_FORMAT,
                MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface);
        format.setInteger(MediaFormat.KEY_BIT_RATE, bitrate);
        format.setInteger(MediaFormat.KEY_FRAME_RATE, fps);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            // Surface input may arrive at the display's 90/120 Hz refresh rate.
            format.setFloat(MediaFormat.KEY_MAX_FPS_TO_ENCODER, fps);
        }
        format.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 120);
        format.setLong(MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER, 100_000L);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1);
        }

        if (MediaFormat.MIMETYPE_VIDEO_AV1.equals(mime)) {
            format.setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.AV1ProfileMain8);
        }
        return format;
    }

    static void probeAv1(long handle, String id, int width, int height, int fps, int megabits, PowerManager power) {
        byte[] config = null;
        byte[] picture = null;
        MediaCodec probe = null;
        Surface input = null;
        try {
            if (!thermallyConstrained(power)) {
                String mime = MediaFormat.MIMETYPE_VIDEO_AV1;
                probe = MediaCodec.createEncoderByType(mime);
                probe.configure(encoderFormat(mime, width, height, fps, megabits * 1_000_000),
                        null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
                input = probe.createInputSurface();
                probe.start();
                var canvas = input.lockHardwareCanvas();
                try {
                    canvas.drawColor(Color.GRAY);
                } finally {
                    input.unlockCanvasAndPost(canvas);
                }
                var info = new MediaCodec.BufferInfo();
                long deadline = SystemClock.elapsedRealtime() + 450;
                while (SystemClock.elapsedRealtime() < deadline) {
                    int output = probe.dequeueOutputBuffer(info, 20_000L);
                    if (output == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                        config = formatParameterSets(probe.getOutputFormat());
                    } else if (output >= 0) {
                        try {
                            if ((info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) {
                                config = outputBytes(probe, output, info);
                            } else if ((info.flags & MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0) {
                                picture = outputBytes(probe, output, info);
                                break;
                            }
                        } finally {
                            probe.releaseOutputBuffer(output, false);
                        }
                    }
                }
            }
        } catch (Exception unavailable) {
            android.util.Log.i("QuietDeskVideo", "AV1 encoder probe unavailable", unavailable);
        } finally {
            try {
                if (input != null) input.release();
                if (probe != null) probe.release();
            } finally {
                NativeBridge.hostFinishAv1Probe(handle, id, config, picture);
            }
        }
    }

    synchronized void setBitrate(int megabits) {
        if (codec == null || !running.get()) {
            return;
        }
        currentMegabits = megabits;
        try {
            Bundle params = new Bundle();
            params.putInt(
                    MediaCodec.PARAMETER_KEY_VIDEO_BITRATE,
                    Math.max(500_000, Math.min(25_000_000, megabits * 1_000_000)));
            codec.setParameters(params);
        } catch (Exception ignored) {
        }
    }

    synchronized void requestKeyFrame() {
        if (codec == null || !running.get()) {
            return;
        }
        try {
            Bundle params = new Bundle();
            params.putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0);
            codec.setParameters(params);
        } catch (Exception ignored) {
        }
    }

    private void drainLoop(MediaCodec activeCodec, long generation, boolean av1) {
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        boolean previousPictureQueued = false;
        long openingDeadline = SystemClock.elapsedRealtime() + 1_500;
        while (running.get() && activeCodec == codec) {
            try {
                if (av1 && SystemClock.elapsedRealtime() >= openingDeadline) {
                    av1Failed = true;
                    return;
                }
                int outIndex = activeCodec.dequeueOutputBuffer(info, 20_000L);
                if (outIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    MediaFormat outFmt = activeCodec.getOutputFormat();
                    byte[] config = formatParameterSets(outFmt);
                    if (config.length > 0) NativeBridge.hostSubmitVideo(hostHandle, generation, av1, true, config);
                } else if (outIndex >= 0) {
                    try {
                        if (info.size > 0) {
                            boolean isConfig =
                                    (info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0;
                            if (!isConfig && !NativeBridge.hostHasFrameCredit(hostHandle)) {
                                if (previousPictureQueued) {
                                    // Give a delayed acknowledgement time to free a slot.
                                    long deadline = SystemClock.elapsedRealtime() + CREDIT_GRACE_MS;
                                    while (running.get() && SystemClock.elapsedRealtime() < deadline
                                            && !NativeBridge.hostHasFrameCredit(hostHandle)) {
                                        SystemClock.sleep(3);
                                    }
                                } else if ((info.flags & MediaCodec.BUFFER_FLAG_KEY_FRAME) == 0) {
                                    // Rust already knows the reference chain has stopped.
                                    continue;
                                }
                            }
                            if (!running.get()) {
                                return;
                            }
                            byte[] bytes = outputBytes(activeCodec, outIndex, info);
                            int result = NativeBridge.hostSubmitVideo(hostHandle, generation, av1, isConfig, bytes);
                            if (result == -1) return;
                            if (av1 && result == -2) {
                                av1Failed = true;
                                return;
                            }
                            if (result == 1) openingDeadline = Long.MAX_VALUE;
                            if (result != 0) {
                                previousPictureQueued = result == 1;
                            }
                        }
                    } finally {
                        activeCodec.releaseOutputBuffer(outIndex, false);
                    }
                }
            } catch (Exception e) {
                if (av1 && running.get() && activeCodec == codec) av1Failed = true;
                break;
            }
        }
    }

    private static byte[] outputBytes(MediaCodec codec, int index, MediaCodec.BufferInfo info) {
        ByteBuffer buffer = codec.getOutputBuffer(index);
        if (buffer == null) return new byte[0];
        byte[] bytes = new byte[info.size];
        buffer.position(info.offset);
        buffer.limit(info.offset + info.size);
        buffer.get(bytes);
        return bytes;
    }

    private static byte[] formatParameterSets(MediaFormat fmt) {
        if (fmt == null) return new byte[0];
        ByteBuffer csd0 = fmt.getByteBuffer("csd-0");
        ByteBuffer csd1 = fmt.getByteBuffer("csd-1");
        int total = (csd0 != null ? csd0.remaining() : 0) + (csd1 != null ? csd1.remaining() : 0);

        byte[] combined = new byte[total];
        int pos = 0;
        if (csd0 != null) {
            ByteBuffer dup = csd0.duplicate();
            int n = dup.remaining();
            dup.get(combined, pos, n);
            pos += n;
        }
        if (csd1 != null) {
            ByteBuffer dup = csd1.duplicate();
            int n = dup.remaining();
            dup.get(combined, pos, n);
        }
        return combined;
    }

    private synchronized void stopEncoderOnly() {
        running.set(false);
        Thread t = drainThread;
        drainThread = null;
        if (t != null) {
            try {
                t.join(350L);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }
        }
        if (virtualDisplay != null) {
            try {
                virtualDisplay.setSurface(null);
            } catch (Exception ignored) {
            }
        }
        if (codec != null) {
            try {
                codec.stop();
            } catch (Exception ignored) {
            }
            try {
                codec.release();
            } catch (Exception ignored) {
            }
            codec = null;
        }
        if (inputSurface != null) {
            try {
                inputSurface.release();
            } catch (Exception ignored) {
            }
            inputSurface = null;
        }
    }

    synchronized void releaseAll() {
        stopEncoderOnly();
        if (virtualDisplay != null) {
            try {
                virtualDisplay.release();
            } catch (Exception ignored) {
            }
            virtualDisplay = null;
        }
    }
}
