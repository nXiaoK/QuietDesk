package local.quietdesk.mobile.session;

import android.media.MediaFormat;
import java.nio.ByteBuffer;
import java.util.Arrays;

/** Configures MediaCodec from the parameter sets preceding a QuietDesk Annex B keyframe. */
final class VideoCodecConfig {
    private VideoCodecConfig() {}

    static int configure(MediaFormat format, boolean hevc, byte[] packet, int start) {
        // The native bridge emits a four-byte start code before every parameter set and NAL.
        int firstEnd = parameterEnd(packet, start, hevc, hevc ? 32 : 7);
        int secondEnd = parameterEnd(packet, firstEnd, hevc, hevc ? 33 : 8);
        int picture = hevc ? parameterEnd(packet, secondEnd, true, 34) : secondEnd;
        if (picture < 0) {
            // Preserve the in-band path for a keyframe with an unrecognized parameter layout.
            return start;
        }
        if (hevc) {
            format.setByteBuffer("csd-0", copy(packet, start, picture));
        } else {
            format.setByteBuffer("csd-0", copy(packet, start, firstEnd));
            format.setByteBuffer("csd-1", copy(packet, firstEnd, picture));
        }
        return picture;
    }

    private static int parameterEnd(byte[] data, int start, boolean hevc, int type) {
        int headerBytes = hevc ? 2 : 1;
        if (start < 0 || start + 4 + headerBytes >= data.length || !startCode(data, start)) {
            return -1;
        }
        int header = data[start + 4] & 0xff;
        if ((header & 0x80) != 0 || (hevc && (data[start + 5] & 7) == 0)
                || (hevc ? (header >> 1) & 0x3f : header & 0x1f) != type) {
            return -1;
        }
        for (int i = start + 5; i + 4 < data.length; i++) {
            if (startCode(data, i)) {
                return i > start + 4 + headerBytes ? i : -1;
            }
        }
        return -1;
    }

    private static boolean startCode(byte[] data, int i) {
        return data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 0 && data[i + 3] == 1;
    }

    private static ByteBuffer copy(byte[] data, int start, int end) {
        return ByteBuffer.wrap(Arrays.copyOfRange(data, start, end));
    }
}
