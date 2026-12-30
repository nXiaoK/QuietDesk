package local.quietdesk.mobile.session;

import android.content.Context;
import android.graphics.Bitmap;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.media.MediaFormat;
import android.os.Build;
import android.os.PowerManager;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.util.Log;
import android.view.PixelCopy;
import android.view.Surface;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.util.LinkedHashMap;
import java.util.Objects;
import java.util.UUID;
import java.util.concurrent.atomic.AtomicBoolean;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.core.NativeBridge;

/**
 * Low-latency hardware H.264 / HEVC / AV1 decoder rendering directly onto a SurfaceView Surface
 * and reporting frame decode acknowledgements back to `quietdesk-core`.
 */
public final class VideoSurfaceDecoder {
    private final long sessionHandle;
    private final Surface surface;
    private final Runnable onFirstFrameRendered;
    private final AtomicBoolean running = new AtomicBoolean(false);
    record Identity(UUID sessionID, long transportEpoch, long codecEpoch) {}
    record Presented(Identity stream, int width, int height) {}
    private record Submitted(long at, Identity identity) {}
    interface PresentationListener {
        void changed(VideoSurfaceDecoder decoder, Presented frame);
    }

    private static final int HEADER_BYTES = 40;
    private static final int KEY_FRAME = 1;
    private static final int NEW_STREAM = 2;
    private static final long CODEC_STALL_MS = 1_000;
    private final LinkedHashMap<Long, Submitted> submittedAt = new LinkedHashMap<>();
    // Codec callbacks are asynchronous and can lag behind released output buffers.
    private final LinkedHashMap<Long, Presented> released = new LinkedHashMap<>();
    private PresentationListener presentationListener;
    private MediaCodec presentingCodec;
    private Presented presented;
    private long renderedTag, releasedTag;
    private long renderedAt;

    synchronized Presented screenshotFrame() {
        return running.get() && presentingCodec != null && renderedTag != 0
                && SystemClock.elapsedRealtime() - renderedAt < 3_000 ? presented : null;
    }

    synchronized boolean copyPresented(Presented frame, Bitmap target, Handler handler,
                                       PixelCopy.OnPixelCopyFinishedListener done) {
        if (!frame.equals(screenshotFrame()) || renderedTag != releasedTag) return false;
        long tag = renderedTag;
        PixelCopy.request(surface, target, result -> {
            boolean sameBuffer;
            synchronized (this) {
                sameBuffer = releasedTag == tag && frame.equals(screenshotFrame());
            }
            done.onPixelCopyFinished(sameBuffer ? result : PixelCopy.ERROR_SOURCE_NO_DATA);
        }, handler);
        return true;
    }

    void setPresentationListener(PresentationListener listener) {
        presentationListener = listener;
    }

    private synchronized void retirePresentation() {
        presentingCodec = null;
        renderedTag = releasedTag = 0;
        released.clear();
        if (presentationListener != null) {
            new Handler(Looper.getMainLooper()).post(() -> publishPresentation(null, null, 0));
        }
    }

    private void publishPresentation(MediaCodec codec, Presented frame, long tag) {
        synchronized (this) {
            if (!running.get() || (codec != null && codec != presentingCodec)) return;
            if (codec != null) {
                released.entrySet().removeIf(entry -> entry.getKey() <= tag);
                renderedTag = tag;
                renderedAt = SystemClock.elapsedRealtime();
            }
            if (Objects.equals(presented, frame)) return;
            presented = frame;
        }
        presentationListener.changed(this, frame);
    }

    private Thread workerThread;
    private volatile int configuredCodec = -1;
    private volatile int streamWidth = 1920;
    private volatile int streamHeight = 1080;
    private volatile boolean renderedOnce;
    private String decoderComponent;
    private boolean standardLowLatency;
    private int unexpectedResets;
    private long lastOutputMs = -1;
    private long lastInputToOutputMs;

    private final PowerManager power;

    public VideoSurfaceDecoder(PowerManager power, long sessionHandle, Surface surface, int initialWidth, int initialHeight, Runnable onFirstFrameRendered) {
        this.power = power;
        this.sessionHandle = sessionHandle;
        this.surface = surface;
        this.streamWidth = Math.max(2, initialWidth);
        this.streamHeight = Math.max(2, initialHeight);
        this.onFirstFrameRendered = onFirstFrameRendered;
    }

    public void updateDimensions(int width, int height) {
        if (width >= 2 && height >= 2) {
            this.streamWidth = width;
            this.streamHeight = height;
        }
    }

    public int currentCodec() {
        return configuredCodec;
    }

    public synchronized String diagnosticSummary(Context context) {
        String pending = context.getString(R.string.session_waiting);
        String noSample = context.getString(R.string.session_no_sample);
        return context.getString(R.string.session_decoder_summary,
                decoderComponent == null ? pending : decoderComponent,
                decoderComponent == null ? pending : context.getString(standardLowLatency ? R.string.session_enabled : R.string.session_disabled),
                lastOutputMs < 0 ? noSample : context.getString(R.string.session_millis, lastInputToOutputMs),
                lastOutputMs < 0 ? noSample : context.getString(R.string.session_millis, SystemClock.elapsedRealtime() - lastOutputMs),
                unexpectedResets);
    }

    public void start() {
        if (!running.compareAndSet(false, true)) {
            return;
        }
        workerThread = new Thread(this::decodeLoop, "quietdesk-mediacodec");
        workerThread.setPriority(Thread.MAX_PRIORITY);
        workerThread.start();
    }

    public void stop() {
        running.set(false);
        Thread t = workerThread;
        workerThread = null;
        if (t != null) {
            t.interrupt();
            try {
                t.join(600);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }
        }
    }

    static boolean isThermallyConstrained(PowerManager power) {
        return power != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
                && power.getCurrentThermalStatus() >= PowerManager.THERMAL_STATUS_SEVERE;
    }

    private void decodeLoop() {
        MediaCodec codec = null;
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        byte[] pending = null;
        int inputOffset = HEADER_BYTES;
        long tag = 0;
        long pendingSince = 0;
        int minimumInputBytes = 0;
        boolean recoveryRequested = false;

        try {
            while (running.get() && !Thread.currentThread().isInterrupted()) {
                try {
                    if (pending == null) {
                        pending = NativeBridge.viewerPopVideoFrame(sessionHandle);
                        if (pending != null) {
                            inputOffset = HEADER_BYTES;
                            pendingSince = SystemClock.elapsedRealtime();
                            tag = ((long) readBeInt(pending, 0) << 32)
                                    | Integer.toUnsignedLong(readBeInt(pending, 4));
                            int codecId = readBeInt(pending, 8);
                            int flags = readBeInt(pending, 12);
                            if (codecId == 2 && isThermallyConstrained(power)) {
                                throw new IllegalStateException("AV1 thermal limit reached");
                            }
                            if ((flags & NEW_STREAM) != 0 || codecId != configuredCodec) {
                                if (codec != null) {
                                    retirePresentation();
                                    safeRelease(codec);
                                    codec = null;
                                }
                                // A legacy picture can still be pending as negotiated media takes over.
                                // Release its local receipt without acknowledging an output that never arrived.
                                for (long unfinished : submittedAt.keySet()) {
                                    NativeBridge.viewerFinishVideoFrame(sessionHandle, unfinished, false, false);
                                }
                                submittedAt.clear();
                                configuredCodec = -1;
                            }
                            if (codec == null) {
                                if ((flags & KEY_FRAME) == 0) {
                                    if (!recoveryRequested) {
                                        recoveryRequested = NativeBridge.viewerFinishVideoFrame(sessionHandle, tag, false, false);
                                    }
                                    pending = null;
                                    continue;
                                }
                                recoveryRequested = false;
                                boolean hevc = codecId == 1;
                                String mime = codecId == 2 ? MediaFormat.MIMETYPE_VIDEO_AV1
                                        : hevc ? MediaFormat.MIMETYPE_VIDEO_HEVC : MediaFormat.MIMETYPE_VIDEO_AVC;
                                MediaFormat format = MediaFormat.createVideoFormat(mime, streamWidth, streamHeight);
                                inputOffset = codecId == 2 ? HEADER_BYTES : VideoCodecConfig.configure(format, hevc, pending, HEADER_BYTES);
                                codec = createConfiguredDecoder(mime, format,
                                        Math.max(minimumInputBytes, pending.length - inputOffset));
                                configuredCodec = codecId;
                            }
                        }
                    }

                    if (codec == null) {
                        Thread.sleep(4);
                        continue;
                    }
                    drainOutput(codec, info, pending == null ? 4_000 : 0);
                    long now = SystemClock.elapsedRealtime();
                    if (!submittedAt.isEmpty() && now - submittedAt.values().iterator().next().at() >= CODEC_STALL_MS) {
                        throw new IllegalStateException("decoder produced no output");
                    }
                    if (pending == null) {
                        continue;
                    }
                    int index = codec.dequeueInputBuffer(4_000);
                    if (index < 0) {
                        if (now - pendingSince >= CODEC_STALL_MS) {
                            throw new IllegalStateException("decoder has no input buffer");
                        }
                        // Backpressure: hold exactly this compressed picture until the codec accepts it.
                        continue;
                    }
                    ByteBuffer input = codec.getInputBuffer(index);
                    int bytes = pending.length - inputOffset;
                    if (input == null || input.capacity() < bytes) {
                        minimumInputBytes = Math.max(minimumInputBytes, bytes);
                        throw new IllegalStateException("decoder input buffer is too small");
                    }
                    input.clear();
                    input.put(pending, inputOffset, bytes);
                    int flags = (readBeInt(pending, 12) & KEY_FRAME) != 0 ? MediaCodec.BUFFER_FLAG_KEY_FRAME : 0;
                    codec.queueInputBuffer(index, 0, bytes, tag, flags);
                    ByteBuffer header = ByteBuffer.wrap(pending);
                    long transport = Integer.toUnsignedLong(header.getInt(32));
                    long epoch = Integer.toUnsignedLong(header.getInt(36));
                    Identity identity = transport == 0 || epoch == 0 ? null
                            : new Identity(new UUID(header.getLong(16), header.getLong(24)), transport, epoch);
                    submittedAt.put(tag, new Submitted(SystemClock.elapsedRealtime(), identity));
                    pending = null;
                } catch (Exception failure) {
                    if (!running.get()) {
                        break;
                    }
                    if (failure instanceof InterruptedException) {
                        Thread.currentThread().interrupt();
                        break;
                    }
                    synchronized (this) {
                        unexpectedResets++;
                    }
                    Log.w("QuietDeskVideo", "Resetting the video decoder", failure);
                    if (!recoveryRequested && running.get()) {
                        long failedTag = pending != null ? tag
                                : submittedAt.isEmpty() ? 0 : submittedAt.keySet().iterator().next();
                        if (failedTag != 0) {
                            recoveryRequested = NativeBridge.viewerFinishVideoFrame(sessionHandle, failedTag, false, true);
                        }
                    }
                    if (codec != null) {
                        retirePresentation();
                        safeRelease(codec);
                        codec = null;
                    }
                    configuredCodec = -1;
                    submittedAt.clear();
                    pending = null;
                }
            }
        } finally {
            if (codec != null) {
                safeRelease(codec);
            }
            // Surface destruction may leave the final submitted frame with no output callback.
            long unfinished = pending != null ? tag : submittedAt.isEmpty() ? 0 : submittedAt.keySet().iterator().next();
            if (!recoveryRequested && unfinished != 0) {
                NativeBridge.viewerFinishVideoFrame(sessionHandle, unfinished, false, false);
            }
            submittedAt.clear();
        }
    }

    private void drainOutput(MediaCodec codec, MediaCodec.BufferInfo info, long timeoutUs) {
        int newest = -1;
        long newestTag = 0;
        Identity newestIdentity = null;
        while (running.get()) {
            int index = codec.dequeueOutputBuffer(info, timeoutUs);
            timeoutUs = 0;
            if (index >= 0) {
                long tag = info.presentationTimeUs;
                boolean picture = (info.flags & (MediaCodec.BUFFER_FLAG_CODEC_CONFIG | MediaCodec.BUFFER_FLAG_END_OF_STREAM)) == 0;
                Submitted submitted = picture ? submittedAt.remove(tag) : null;
                // ACK all actual decoder outputs, including those superseded before presentation.
                if (submitted != null && NativeBridge.viewerFinishVideoFrame(sessionHandle, tag, true, false)) {
                    synchronized (this) {
                        lastOutputMs = SystemClock.elapsedRealtime();
                        lastInputToOutputMs = lastOutputMs - submitted.at();
                    }
                    int previous = newest;
                    newest = index;
                    newestTag = tag;
                    newestIdentity = submitted.identity();
                    index = previous;
                }
                if (index >= 0) {
                    codec.releaseOutputBuffer(index, false);
                }
            } else if (index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                MediaFormat fmt = codec.getOutputFormat();
                if (fmt.containsKey(MediaFormat.KEY_WIDTH) && fmt.containsKey(MediaFormat.KEY_HEIGHT)) {
                    streamWidth = fmt.getInteger(MediaFormat.KEY_WIDTH);
                    streamHeight = fmt.getInteger(MediaFormat.KEY_HEIGHT);
                }
            } else {
                break;
            }
        }
        // decodeLoop releases the whole codec (and all owned slots) on errors during draining.
        if (newest < 0) {
            return;
        }
        if (!running.get()) {
            codec.releaseOutputBuffer(newest, false);
            return;
        }
        // Input PTS is a receipt tag. SurfaceView needs a timestamp in its monotonic clock domain
        // so it can present or replace this image at the next vsync.
        if (presentationListener != null) {
            MediaFormat output = codec.getOutputFormat(newest);
            int width = visibleSize(output, MediaFormat.KEY_WIDTH, "crop-left", "crop-right");
            int height = visibleSize(output, MediaFormat.KEY_HEIGHT, "crop-top", "crop-bottom");
            synchronized (this) {
                releasedTag = newestTag;
                released.put(newestTag, new Presented(newestIdentity, width, height));
                if (released.size() > 64) released.remove(released.keySet().iterator().next());
            }
        }
        codec.releaseOutputBuffer(newest, System.nanoTime());
        if (!renderedOnce) {
            renderedOnce = true;
            if (onFirstFrameRendered != null) {
                onFirstFrameRendered.run();
            }
        }
    }

    private static int visibleSize(MediaFormat format, String size, String low, String high) {
        if (format.containsKey(low) && format.containsKey(high)) {
            return format.getInteger(high) - format.getInteger(low) + 1;
        }
        return format.getInteger(size, 0);
    }

    MediaCodec createConfiguredDecoder(String mime, MediaFormat format, int minimumInputBytes) throws IOException {
        format.setInteger(MediaFormat.KEY_PRIORITY, 0);
        // Some codecs otherwise choose an input buffer smaller than a detailed desktop IDR.
        format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, Math.max(minimumInputBytes, streamWidth * streamHeight * 3 / 4));
        MediaCodec decoder = MediaCodec.createDecoderByType(mime);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            String lowLatencyName = lowLatencyComponent(decoder, mime, format);
            if (lowLatencyName != null) {
                try {
                    if (!lowLatencyName.equals(decoder.getName())) {
                        safeRelease(decoder);
                        decoder = MediaCodec.createByCodecName(lowLatencyName);
                    }
                    return startDecoder(decoder, format, true);
                } catch (IOException | RuntimeException failure) {
                    Log.w("QuietDeskVideo", "Low latency unavailable on " + lowLatencyName + ", retrying the default decoder", failure);
                    decoder = MediaCodec.createDecoderByType(mime);
                }
            }
        }
        return startDecoder(decoder, format, false);
    }

    private static String lowLatencyComponent(MediaCodec decoder, String mime, MediaFormat format) {
        try {
            MediaCodecInfo preferred = decoder.getCodecInfo();
            if (supportsLowLatency(preferred, mime, format)) {
                return decoder.getName();
            }
            for (MediaCodecInfo info : new MediaCodecList(MediaCodecList.REGULAR_CODECS).getCodecInfos()) {
                if (!info.isEncoder() && !info.isAlias() && info.isHardwareAccelerated()
                        && !info.getCanonicalName().equals(preferred.getCanonicalName())
                        && supportsLowLatency(info, mime, format)) {
                    return info.getName();
                }
            }
        } catch (RuntimeException failure) {
            Log.w("QuietDeskVideo", "Unable to query low-latency decoder capabilities", failure);
        }
        return null;
    }

    private static boolean supportsLowLatency(MediaCodecInfo info, String mime, MediaFormat format) {
        try {
            MediaCodecInfo.CodecCapabilities caps = info.getCapabilitiesForType(mime);
            return caps.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)
                    && caps.isFormatSupported(format);
        } catch (IllegalArgumentException unsupportedType) {
            return false;
        }
    }

    private MediaCodec startDecoder(MediaCodec decoder, MediaFormat format, boolean lowLatency) {
        try {
            if (lowLatency) {
                format = new MediaFormat(format);
                format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1);
            }
            decoder.configure(format, surface, null, 0);
            if (presentationListener != null) {
                decoder.setOnFrameRenderedListener((codec, tag, nanos) -> {
                    Presented frame;
                    synchronized (this) {
                        frame = released.get(tag);
                    }
                    if (frame != null) publishPresentation(codec, frame, tag);
                }, new Handler(Looper.getMainLooper()));
                synchronized (this) {
                    presentingCodec = decoder;
                }
            }
            decoder.start();
            synchronized (this) {
                decoderComponent = decoder.getName();
                standardLowLatency = lowLatency;
            }
            return decoder;
        } catch (RuntimeException failure) {
            safeRelease(decoder);
            throw failure;
        }
    }

    static void safeRelease(MediaCodec codec) {
        try {
            codec.stop();
        } catch (Exception ignored) {
        }
        try {
            codec.release();
        } catch (Exception ignored) {
        }
    }

    private static int readBeInt(byte[] buf, int offset) {
        return ((buf[offset] & 0xFF) << 24)
                | ((buf[offset + 1] & 0xFF) << 16)
                | ((buf[offset + 2] & 0xFF) << 8)
                | (buf[offset + 3] & 0xFF);
    }
}
