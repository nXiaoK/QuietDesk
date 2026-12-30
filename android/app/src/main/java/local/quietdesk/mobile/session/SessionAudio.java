package local.quietdesk.mobile.session;

import android.annotation.SuppressLint;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.media.AudioAttributes;
import android.media.AudioDeviceInfo;
import android.media.AudioFocusRequest;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioRecord;
import android.media.AudioRecordingConfiguration;
import android.media.MediaRecorder;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import java.util.List;
import java.util.function.Consumer;
import java.util.function.LongSupplier;
import local.quietdesk.mobile.core.NativeBridge;

final class SessionAudio {
    private static final int RATE = 48_000;
    private final Context context;
    private final AudioManager manager;
    private final LongSupplier handle;
    private final Consumer<String> send;
    private final Consumer<Boolean> micChanged;
    private final Runnable interrupted;
    private final boolean fieldCamera;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final BroadcastReceiver noisy = new BroadcastReceiver() {
        @Override public void onReceive(Context context, Intent intent) {
            suspend();
            interrupted.run();
        }
    };
    private AudioFocusRequest focus;
    private boolean systemWanted, listening;
    private AudioTrackPlayer system, voice;
    private Capture capture;

    SessionAudio(Context context, LongSupplier handle, Consumer<String> send,
                 Consumer<Boolean> micChanged, Runnable interrupted) {
        this(context, handle, send, micChanged, interrupted, false);
    }

    SessionAudio(Context context, LongSupplier handle, Consumer<String> send,
                 Consumer<Boolean> micChanged, Runnable interrupted, boolean fieldCamera) {
        this.context = context;
        this.fieldCamera = fieldCamera;
        this.manager = context.getSystemService(AudioManager.class);
        this.handle = handle;
        this.send = send;
        this.micChanged = micChanged;
        this.interrupted = interrupted;
    }

    boolean wantsSystem() { return systemWanted; }
    boolean isListening() { return listening; }

    boolean setSystem(boolean enabled) {
        if (enabled && !requestFocus()) return false;
        systemWanted = enabled;
        if (!enabled) stopSystemPlayer();
        send.accept("{\"op\":\"remoteAudio\",\"enabled\":" + enabled + "}");
        releaseIdleFocus();
        return true;
    }

    void systemReply(boolean enabled, boolean pending) {
        if (pending) return;
        if (enabled && systemWanted && system == null) {
            long session = handle.getAsLong();
            system = new AudioTrackPlayer(AudioAttributes.USAGE_MEDIA, () -> NativeBridge.viewerPopAudioPcm(session));
            system.start();
        } else if (!enabled) {
            systemWanted = false;
            stopSystemPlayer();
            releaseIdleFocus();
        }
    }

    boolean setListening(boolean enabled) {
        if (enabled && !requestFocus()) return false;
        listening = enabled;
        if (fieldCamera) NativeBridge.fieldCameraVoice(handle.getAsLong(), enabled);
        if (!enabled) voiceEpoch(0);
        if (!fieldCamera) send.accept("{\"op\":\"collaborationListen\",\"enabled\":" + enabled + "}");
        releaseIdleFocus();
        return true;
    }

    void voiceEpoch(long epoch) {
        if (voice != null) {
            voice.stop();
            voice = null;
        }
        if (epoch != 0 && listening) {
            long session = handle.getAsLong();
            AudioTrackPlayer player = new AudioTrackPlayer(AudioAttributes.USAGE_VOICE_COMMUNICATION,
                    () -> fieldCamera ? NativeBridge.fieldCameraPopTalkPcm(session, epoch)
                                      : NativeBridge.viewerPopTalkPcm(session, epoch),
                    fieldCamera ? () -> main.post(() -> {
                        if (voice != null && voice.deviceChanged()) {
                            suspend();
                            interrupted.run();
                        }
                    }) : null,
                    fieldCamera ? () -> NativeBridge.fieldCameraVoiceEpoch(session) == epoch : null);
            voice = player;
            player.start();
        }
    }

    @SuppressLint("MissingPermission")
    boolean startTalking(long revision) {
        if (capture != null || !requestFocus()) return false;
        AudioRecord record = null;
        try {
            int minimum = AudioRecord.getMinBufferSize(RATE, AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT);
            record = new AudioRecord.Builder().setAudioSource(MediaRecorder.AudioSource.VOICE_COMMUNICATION)
                    .setAudioFormat(new AudioFormat.Builder().setSampleRate(RATE)
                            .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
                    .setBufferSizeInBytes(Math.max(minimum, 3840)).build();
            record.startRecording();
            if (record.getRecordingState() != AudioRecord.RECORDSTATE_RECORDING) {
                throw new IllegalStateException("microphone did not start");
            }
            AudioRecordingConfiguration configuration = fieldCamera ? record.getActiveRecordingConfiguration() : null;
            if (configuration != null && configuration.isClientSilenced()) {
                throw new IllegalStateException("microphone is silenced");
            }
            long session = handle.getAsLong();
            long epoch = fieldCamera ? NativeBridge.fieldCameraStartTalk(session)
                                     : NativeBridge.viewerStartTalk(session, revision);
            if (epoch == 0) throw new IllegalStateException("speech session unavailable");
            Capture next = new Capture(record, session, epoch);
            capture = next;
            record.registerAudioRecordingCallback(context.getMainExecutor(), new AudioManager.AudioRecordingCallback() {
                @Override public void onRecordingConfigChanged(List<AudioRecordingConfiguration> configs) {
                    if (capture != next) return;
                    AudioRecordingConfiguration config = next.record.getActiveRecordingConfiguration();
                    if (config != null && config.isClientSilenced()) captureInterrupted();
                }
            });
            record.addOnRoutingChangedListener(router -> {
                if (capture != next) return;
                AudioDeviceInfo route = next.record.getRoutedDevice();
                int id = route == null ? 0 : route.getId();
                if (next.route != 0 && next.route != id) captureInterrupted();
                next.route = id;
            }, main);
            next.route = record.getRoutedDevice() == null ? 0 : record.getRoutedDevice().getId();
            new Thread(() -> readMic(next), "quietdesk-push-to-talk").start();
            micChanged.accept(true);
            return true;
        } catch (RuntimeException failure) {
            if (capture != null) {
                stopNative(capture);
                capture = null;
            }
            if (record != null) record.release();
            releaseIdleFocus();
            return false;
        }
    }

    void stopTalking() {
        Capture current = capture;
        if (current == null) return;
        capture = null;
        current.running = false;
        stopNative(current);
        synchronized (current) {
            if (!current.released) {
                try { current.record.stop(); } catch (IllegalStateException ignored) {}
            }
        }
        micChanged.accept(false);
        releaseIdleFocus();
    }

    private void stopNative(Capture current) {
        if (fieldCamera) NativeBridge.fieldCameraStopTalk(current.session, current.epoch);
        else NativeBridge.viewerStopTalk(current.session, current.epoch);
    }

    private void captureInterrupted() {
        if (fieldCamera) {
            suspend();
            interrupted.run();
        } else {
            stopTalking();
        }
    }

    void suspend() {
        stopTalking();
        if (listening) setListening(false);
        if (systemWanted) setSystem(false);
    }

    private void readMic(Capture current) {
        byte[] pcm = new byte[1920];
        int used = 0;
        long last = SystemClock.elapsedRealtime();
        try {
            while (current.running) {
                int read = current.record.read(pcm, used, pcm.length - used, AudioRecord.READ_NON_BLOCKING);
                if (read < 0) break;
                used += read;
                long now = SystemClock.elapsedRealtime();
                if (now - last >= (fieldCamera ? 100 : 250)) break;
                if (used == pcm.length) {
                    if (fieldCamera && now - last > 60) break;
                    if (now - last <= 60 && current.running) {
                        boolean sent = fieldCamera
                                ? NativeBridge.fieldCameraSendTalkPcm(current.session, current.epoch, pcm)
                                : NativeBridge.viewerSendTalkPcm(current.session, current.epoch, pcm);
                        if (!sent) break;
                    }
                    last = now;
                    used = 0;
                } else {
                    Thread.sleep(4);
                }
            }
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } finally {
            synchronized (current) {
                current.record.release();
                current.released = true;
            }
            main.post(() -> { if (capture == current) stopTalking(); });
        }
    }

    private boolean requestFocus() {
        if (focus != null) return true;
        if (manager == null) return false;
        AudioFocusRequest request = new AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                .setAudioAttributes(new AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).build())
                .setWillPauseWhenDucked(true)
                .setOnAudioFocusChangeListener(change -> {
                    if (focus != null && change < 0) {
                        suspend();
                        interrupted.run();
                    }
                }, main).build();
        if (manager.requestAudioFocus(request) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) return false;
        focus = request;
        IntentFilter filter = new IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY);
        if (android.os.Build.VERSION.SDK_INT >= 33) context.registerReceiver(noisy, filter, Context.RECEIVER_NOT_EXPORTED);
        else context.registerReceiver(noisy, filter);
        return true;
    }

    private void releaseIdleFocus() {
        if (!systemWanted && !listening && capture == null && focus != null) {
            AudioFocusRequest request = focus;
            focus = null;
            context.unregisterReceiver(noisy);
            manager.abandonAudioFocusRequest(request);
        }
    }

    private void stopSystemPlayer() {
        if (system != null) {
            system.stop();
            system = null;
        }
    }

    private static final class Capture {
        final AudioRecord record;
        final long session, epoch;
        volatile boolean running = true;
        boolean released;
        int route;

        Capture(AudioRecord record, long session, long epoch) {
            this.record = record;
            this.session = session;
            this.epoch = epoch;
        }
    }
}
