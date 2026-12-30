package local.quietdesk.mobile.host;

import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioPlaybackCaptureConfiguration;
import android.media.AudioRecord;
import android.media.projection.MediaProjection;
import java.util.concurrent.atomic.AtomicBoolean;
import local.quietdesk.mobile.core.NativeBridge;

/**
 * Captures internal playback audio on Android 10+ (API 29+) via AudioPlaybackCaptureConfiguration
 * and feeds 48 kHz stereo 16-bit PCM frames to the Rust Opus encoder.
 */
final class HostAudioPlaybackCapture {
    private static final int SAMPLE_RATE = 48_000;
    private static final int CHANNELS = AudioFormat.CHANNEL_IN_STEREO;
    private static final int ENCODING = AudioFormat.ENCODING_PCM_16BIT;
    // 20 ms of 48 kHz stereo 16-bit PCM = 960 * 2 * 2 = 3840 bytes.
    private static final int CHUNK_BYTES = 3_840;

    private final MediaProjection projection;
    private final long hostHandle;
    private final AtomicBoolean running = new AtomicBoolean(false);
    private AudioRecord recorder;
    private Thread readerThread;

    HostAudioPlaybackCapture(MediaProjection projection, long hostHandle) {
        this.projection = projection;
        this.hostHandle = hostHandle;
    }

    synchronized boolean start() {
        if (running.get()) {
            return true;
        }
        try {
            AudioPlaybackCaptureConfiguration captureCfg =
                    new AudioPlaybackCaptureConfiguration.Builder(projection)
                            .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
                            .addMatchingUsage(AudioAttributes.USAGE_GAME)
                            .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
                            .build();

            AudioFormat audioFmt = new AudioFormat.Builder()
                    .setEncoding(ENCODING)
                    .setSampleRate(SAMPLE_RATE)
                    .setChannelMask(CHANNELS)
                    .build();

            int minBuf = AudioRecord.getMinBufferSize(SAMPLE_RATE, CHANNELS, ENCODING);
            int bufBytes = Math.max(CHUNK_BYTES * 4, minBuf > 0 ? minBuf * 2 : CHUNK_BYTES * 4);

            AudioRecord rec = new AudioRecord.Builder()
                    .setAudioFormat(audioFmt)
                    .setBufferSizeInBytes(bufBytes)
                    .setAudioPlaybackCaptureConfig(captureCfg)
                    .build();

            if (rec.getState() != AudioRecord.STATE_INITIALIZED) {
                rec.release();
                return false;
            }
            rec.startRecording();
            this.recorder = rec;
            this.running.set(true);

            Thread worker = new Thread(() -> readLoop(rec), "qd-host-audio");
            worker.setDaemon(true);
            this.readerThread = worker;
            worker.start();
            return true;
        } catch (Throwable ignored) {
            stop();
            return false;
        }
    }

    private void readLoop(AudioRecord rec) {
        byte[] pcmBuf = new byte[CHUNK_BYTES];
        while (running.get()) {
            int read = rec.read(pcmBuf, 0, pcmBuf.length);
            if (read > 0) {
                if (read == pcmBuf.length) {
                    NativeBridge.hostSubmitAudioPcm(hostHandle, pcmBuf);
                } else {
                    byte[] slice = new byte[read];
                    System.arraycopy(pcmBuf, 0, slice, 0, read);
                    NativeBridge.hostSubmitAudioPcm(hostHandle, slice);
                }
            } else if (read < 0) {
                break;
            }
        }
    }

    synchronized void stop() {
        running.set(false);
        Thread t = readerThread;
        readerThread = null;
        if (t != null) {
            try {
                t.join(250L);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }
        }
        if (recorder != null) {
            try {
                recorder.stop();
            } catch (Exception ignored) {
            }
            try {
                recorder.release();
            } catch (Exception ignored) {
            }
            recorder = null;
        }
    }
}
