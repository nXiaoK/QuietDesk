package local.quietdesk.mobile.session;

import android.content.Context;
import android.graphics.SurfaceTexture;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaFormat;
import android.os.SystemClock;
import android.util.Log;
import android.view.Surface;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.util.List;
import local.quietdesk.mobile.R;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

final class ViewerVideoCapabilities {
    private static final String TAG = "QuietDeskVideo";
    private static final int MAX_RENDER_FRAME_RATE = 60;
    private static final int BASELINE_FRAME_RATE = 30;
    private static final int BASELINE_MEGABITS = 12;
    private static final int MAX_STREAM_MEGABITS = 100;

    private ViewerVideoCapabilities() {}

    static JSONArray detectDecoders(Context context) {
        JSONArray decoders = new JSONArray();
        JSONObject avc = detectAvc();
        if (avc != null) decoders.put(avc);
        JSONObject hevc = detectOpeningDecoder(context, false);
        if (hevc != null) decoders.put(hevc);
        if (!VideoSurfaceDecoder.isThermallyConstrained(context.getSystemService(android.os.PowerManager.class))) {
            JSONObject av1 = detectOpeningDecoder(context, true);
            if (av1 != null) decoders.put(av1);
        }
        return decoders;
    }

    private static JSONObject detectAvc() {
        MediaCodec decoder = null;
        try {
            decoder = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC);
            return limits(decoder, MediaFormat.MIMETYPE_VIDEO_AVC, "h264");
        } catch (IOException | RuntimeException failure) {
            Log.i(TAG, "Viewer decoder capability unavailable for h264", failure);
            // Retain legacy request limits only if the AVC decoder itself could be created.
            return decoder == null ? null : limits("h264", BASELINE_FRAME_RATE, BASELINE_MEGABITS);
        } finally {
            if (decoder != null) VideoSurfaceDecoder.safeRelease(decoder);
        }
    }

    private static JSONObject detectOpeningDecoder(Context context, boolean av1) {
        String mime = av1 ? MediaFormat.MIMETYPE_VIDEO_AV1 : MediaFormat.MIMETYPE_VIDEO_HEVC;
        String codec = av1 ? "av1" : "hevc";
        try {
            byte[] sample;
            try (InputStream input = context.getResources().openRawResource(av1 ? R.raw.viewer_av1_probe : R.raw.viewer_hevc_probe)) {
                ByteArrayOutputStream bytes = new ByteArrayOutputStream();
                byte[] block = new byte[1024];
                for (int count; (count = input.read(block)) != -1;) bytes.write(block, 0, count);
                sample = bytes.toByteArray();
            }
            MediaFormat format = MediaFormat.createVideoFormat(mime, 128, 128);
            int picture = av1 ? 0 : VideoCodecConfig.configure(format, true, sample, 0);
            SurfaceTexture texture = new SurfaceTexture(false);
            try {
                Surface surface = new Surface(texture);
                try {
                    VideoSurfaceDecoder renderer = new VideoSurfaceDecoder(null, 0, surface, 128, 128, null);
                    MediaCodec decoder = renderer.createConfiguredDecoder(mime, format, sample.length - picture);
                    try {
                        // The media host waits for the decoded opening picture before sending more input.
                        if (decodesOpeningPicture(decoder, sample, picture)) return limits(decoder, mime, codec);
                        Log.i(TAG, codec + " capability probe produced no opening picture");
                    } finally {
                        VideoSurfaceDecoder.safeRelease(decoder);
                    }
                } finally {
                    surface.release();
                }
            } finally {
                texture.release();
            }
        } catch (IOException | RuntimeException failure) {
            Log.i(TAG, "Viewer decoder capability unavailable for " + codec, failure);
        }
        return null;
    }

    private static boolean decodesOpeningPicture(MediaCodec decoder, byte[] sample, int picture) {
        int input = decoder.dequeueInputBuffer(100_000);
        if (input < 0) return false;
        ByteBuffer buffer = decoder.getInputBuffer(input);
        if (buffer == null || buffer.remaining() < sample.length - picture) return false;
        buffer.put(sample, picture, sample.length - picture);
        decoder.queueInputBuffer(input, 0, sample.length - picture, 1, 0);
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        long deadline = SystemClock.elapsedRealtime() + 400;
        while (!Thread.currentThread().isInterrupted() && SystemClock.elapsedRealtime() < deadline) {
            int output = decoder.dequeueOutputBuffer(info, 20_000);
            if (output < 0) continue;
            boolean decoded = info.size > 0 && info.presentationTimeUs == 1
                    && (info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0;
            decoder.releaseOutputBuffer(output, false);
            if (decoded) return true;
        }
        return false;
    }

    private static JSONObject limits(MediaCodec decoder, String mime, String codec) {
        MediaCodecInfo info = decoder.getCodecInfo();
        MediaCodecInfo.VideoCapabilities caps = info.getCapabilitiesForType(mime).getVideoCapabilities();
        int fps = Math.min(realtimeFrameRate(info, caps), caps.getSupportedFrameRates().getUpper());
        int mbps = Math.min(MAX_STREAM_MEGABITS, caps.getBitrateRange().getUpper() / 1_000_000);
        Log.i(TAG, "Viewer decoder " + codec + " via " + decoder.getName()
                + ", hardware=" + info.isHardwareAccelerated() + ", request ceiling " + fps + " fps / " + mbps + " Mbps");
        return limits(codec, fps, mbps);
    }

    private static int realtimeFrameRate(MediaCodecInfo info, MediaCodecInfo.VideoCapabilities caps) {
        if (!info.isHardwareAccelerated()) return BASELINE_FRAME_RATE;
        List<MediaCodecInfo.VideoCapabilities.PerformancePoint> points = caps.getSupportedPerformancePoints();
        if (points == null) return BASELINE_FRAME_RATE;
        // Older renderers and devices with undeclared throughput use the 30-fps request ceiling.
        var target = MediaCodecInfo.VideoCapabilities.PerformancePoint.FHD_60;
        for (var point : points) {
            if (point.covers(target)) return MAX_RENDER_FRAME_RATE;
        }
        return BASELINE_FRAME_RATE;
    }

    private static JSONObject limits(String codec, int fps, int mbps) {
        try {
            return new JSONObject().put("codec", codec).put("maximumFrameRate", fps).put("maximumMegabits", mbps);
        } catch (JSONException impossible) {
            throw new AssertionError(impossible);
        }
    }
}
