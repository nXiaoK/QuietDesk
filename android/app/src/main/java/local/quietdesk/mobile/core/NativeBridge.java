package local.quietdesk.mobile.core;

import java.nio.charset.StandardCharsets;

public final class NativeBridge {
    static {
        try {
            System.loadLibrary("quietdesk_account_helper");
        } catch (UnsatisfiedLinkError ignored) {
            // Optional when running stripped unit environments without Go c-shared.
        }
        System.loadLibrary("quietdesk_mobile_jni");
        byte[] anchors = RelaySystemTrust.anchors();
        if (anchors.length != 0) {
            installSystemRelayAnchors(anchors);
        }
    }

    private NativeBridge() {}

    public static native void configureOutboundProxy(String profiles);
    public static native boolean validateOutboundProxy(String profile);

    public static native String parseInvitation(String text);

    public static native String normalizePairingCode(String code);

    public static native String encodeQr(String text);

    public static native String decodeQrLuminance(byte[] yPlane, int width, int height, int rowStride);

    public static native long fieldCameraStart(String code);
    public static native String fieldCameraPoll(long handle);
    public static native boolean fieldCameraDecision(long handle, boolean allow, String technician);
    public static native boolean fieldCameraReset(long handle, boolean frozen);
    public static native boolean fieldCameraFrame(long handle, byte[] jpeg);
    public static native void fieldCameraStop(long handle);
    public static native void fieldCameraVoice(long handle, boolean enabled);
    public static native long fieldCameraVoiceEpoch(long handle);
    public static native long fieldCameraStartTalk(long handle);
    public static native void fieldCameraStopTalk(long handle, long epoch);
    public static native boolean fieldCameraSendTalkPcm(long handle, long epoch, byte[] pcm);
    public static native float[] fieldCameraPopTalkPcm(long handle, long epoch);

    public static native long viewerStart(String configJson);

    public static native long approvalStart(String configJson);

    public static native String approvalStatus(long handle);

    public static native void approvalStop(long handle);

    public static native int viewerCommand(long handle, String commandJson);

    public static native long viewerScreenshotToken(long handle, long sessionHigh, long sessionLow,
                                                    long transportEpoch, long codecEpoch, int width, int height);
    public static native String viewerPollEvents(long handle, int maxEvents);

    public static native long viewerStartTalk(long handle, long revision);
    public static native void viewerStopTalk(long handle, long epoch);
    public static native boolean viewerSendTalkPcm(long handle, long epoch, byte[] pcm);
    public static native float[] viewerPopTalkPcm(long handle, long epoch);
    public static native byte[] viewerPopVideoFrame(long handle);

    public static native boolean viewerFinishVideoFrame(long handle, long tag, boolean decoded, boolean downgrade);

    public static native byte[] viewerGetCursorPng(long handle, long imageSeq);

    public static native float[] viewerPopAudioPcm(long handle);

    public static native byte[] viewerPopReceivedPng(long handle);

    public static native int viewerStageClipboardPng(long handle, byte[] pngBytes);

    public static native String relayProbeCertificate(String endpoint);

    public static native String relayInspectNode(String configJson);

    private static native boolean installSystemRelayAnchors(byte[] anchors);

    public static String accountCommand(String commandJson) {
        byte[] reply = accountCommandUtf8(commandJson.getBytes(StandardCharsets.UTF_8));
        return reply == null ? "" : new String(reply, StandardCharsets.UTF_8);
    }

    private static native byte[] accountCommandUtf8(byte[] commandJson);

    public static String terminalCommand(String commandJson) {
        byte[] data = commandJson.getBytes(StandardCharsets.UTF_8);
        try {
            byte[] reply = terminalCommandUtf8(data);
            return reply == null ? "" : new String(reply, StandardCharsets.UTF_8);
        } finally {
            java.util.Arrays.fill(data, (byte) 0);
        }
    }

    private static native byte[] terminalCommandUtf8(byte[] commandJson);

    public static String accountFilesCommand(String commandJson) {
        byte[] reply = accountFilesCommandUtf8(commandJson.getBytes(StandardCharsets.UTF_8));
        return reply == null ? "" : new String(reply, StandardCharsets.UTF_8);
    }

    private static native byte[] accountFilesCommandUtf8(byte[] commandJson);

    public static native String portMappingCommand(String cmdJson);

    public static native String selectAndroidUpdate(String reqJson);

    public static native String verifyAndroidUpdate(String reqJson);

    public static native String verifyApkFile(String reqJson);

    public static native String formatInvitation(String address, int port, String pairingCode);

    public static native String hostStart(String configJson);
    public static native String hostStartWithAccountTrust(String configJson,
            local.quietdesk.mobile.storage.AccountHostTrustStore store);

    public static native boolean hostHasFrameCredit(long handle);

    public static native int hostSubmitVideo(long handle, long generation, boolean av1, boolean config, byte[] bytes);
    public static native void hostFinishEncoderConfigure(long handle, long generation, boolean av1);
    public static native void hostFinishAv1Probe(long handle, String id, byte[] config, byte[] picture);

    public static native int hostSubmitAudioPcm(long handle, byte[] pcmLeBytes);

    private static native byte[] hostPollEventsUtf8(long handle);

    public static String hostPollEvents(long handle) {
        return new String(hostPollEventsUtf8(handle), StandardCharsets.UTF_8);
    }

    public static native String hostCommand(long handle, String cmdJson);

    public static native void hostStop(long handle);

    public static native void viewerStop(long handle);
}
