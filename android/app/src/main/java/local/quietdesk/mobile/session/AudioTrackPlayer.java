package local.quietdesk.mobile.session;

import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioDeviceInfo;
import android.os.Handler;
import android.os.Looper;
import android.media.AudioTrack;
import java.util.function.BooleanSupplier;
import java.util.function.Supplier;

/** One device queue per decoded audio lane. The session owns focus for all lanes. */
final class AudioTrackPlayer {
    private final int usage;
    private final Supplier<float[]> pop;
    private volatile boolean running;
    private Thread worker;
    private final Runnable routeChanged;
    private final BooleanSupplier currentEpoch;
    private volatile boolean deviceChanged;

    AudioTrackPlayer(int usage, Supplier<float[]> pop) {
        this(usage, pop, null, null);
    }

    AudioTrackPlayer(int usage, Supplier<float[]> pop, Runnable routeChanged, BooleanSupplier currentEpoch) {
        this.usage = usage;
        this.routeChanged = routeChanged;
        this.currentEpoch = currentEpoch;
        this.pop = pop;
    }

    boolean deviceChanged() { return deviceChanged; }

    void start() {
        running = true;
        worker = new Thread(this::playLoop, "quietdesk-audiotrack");
        worker.start();
    }

    void stop() {
        running = false;
        worker.interrupt();
        try {
            worker.join(100);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    private void playLoop() {
        AudioTrack track = null;
        try {
            float[] pcm = null;
            if (currentEpoch != null) {
                while (running && currentEpoch.getAsBoolean() && (pcm = pop.get()) == null) {
                    Thread.sleep(5);
                }
                if (pcm == null) return;
            }
            int minBuffer = AudioTrack.getMinBufferSize(48_000, AudioFormat.CHANNEL_OUT_STEREO,
                    AudioFormat.ENCODING_PCM_FLOAT);
            track = new AudioTrack.Builder()
                    .setAudioAttributes(new AudioAttributes.Builder().setUsage(usage).build())
                    .setAudioFormat(new AudioFormat.Builder().setSampleRate(48_000)
                            .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
                            .setEncoding(AudioFormat.ENCODING_PCM_FLOAT).build())
                    .setBufferSizeInBytes(Math.max(minBuffer, 960 * 2 * 4 * 2))
                    .setTransferMode(AudioTrack.MODE_STREAM)
                    .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
                    .build();
            if (!running || (currentEpoch != null && !currentEpoch.getAsBoolean())) return;
            track.play();
            if (routeChanged != null) {
                AudioDeviceInfo initial = track.getRoutedDevice();
                int[] route = {initial == null ? 0 : initial.getId()};
                track.addOnRoutingChangedListener(output -> {
                    AudioDeviceInfo device = output.getRoutedDevice();
                    int next = device == null ? 0 : device.getId();
                    if (running && route[0] != 0 && route[0] != next) {
                        deviceChanged = true;
                        running = false;
                        routeChanged.run();
                    }
                    route[0] = next;
                }, new Handler(Looper.getMainLooper()));
            }
            int offset = 0;
            while (running && (currentEpoch == null || currentEpoch.getAsBoolean())) {
                if (pcm == null) {
                    pcm = pop.get();
                    offset = 0;
                }
                if (pcm == null) {
                    Thread.sleep(5);
                    continue;
                }
                int count = track.write(pcm, offset, pcm.length - offset, AudioTrack.WRITE_NON_BLOCKING);
                if (count < 0) break;
                offset += count;
                if (offset == pcm.length) pcm = null;
                else Thread.sleep(5);
            }
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (RuntimeException failure) {
            android.util.Log.w("QuietDeskAudio", "Unable to play session audio", failure);
        } finally {
            if (track != null) {
                try {
                    track.pause();
                    track.flush();
                } catch (IllegalStateException ignored) {
                }
                track.release();
            }
        }
    }
}
