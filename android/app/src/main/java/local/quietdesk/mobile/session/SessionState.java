package local.quietdesk.mobile.session;

import java.util.ArrayList;
import java.util.List;
import local.quietdesk.mobile.storage.DeviceRecord;
import local.quietdesk.mobile.storage.DeviceRecordStore;
import org.json.JSONObject;

/** Authenticated peer capabilities and the last applied session values. UI thread only. */
final class SessionState {
    boolean accountViewer;
    static final class DisplayItem {
        final long id;
        final String name;
        final int width;
        final int height;
        final boolean isMain;

        DisplayItem(long id, String name, int width, int height, boolean isMain) {
            this.id = id;
            this.name = name;
            this.width = width;
            this.height = height;
            this.isMain = isMain;
        }
    }
    DeviceRecordStore store;
    DeviceRecord record;
    JSONObject collaborationCapabilities;
    String hostName = "";
    boolean pictureReady;
    long receivedPictureBytes;
    int videoWidth = 1920;
    int videoHeight = 1080;
    long appliedLongestEdge = 1920;
    long appliedFps = 60;
    long appliedMbps = 12;
    double latestRttMs = -1;
    boolean connected;
    boolean hostCanControl;
    boolean viewOnly;
    boolean usingNearbyAddress;
    boolean applicationOnly;
    boolean supportsLiveSettings;
    SessionCodecs codecs;
    SessionMeter meter;
    boolean supportsRelativeMouse;
    boolean supportsTypeText;
    boolean supportsInputActions;
    boolean supportsApplicationInputActions;
    boolean supportsRemoteAudio;
    boolean remoteAudioEnabled;
    boolean supportsClipboardSync;
    boolean supportsSessionEffects;
    boolean supportsSessionLock;
    boolean supportsDisplayDimming;
    boolean builtInDisplayDimmable;
    boolean supportsSessionUnlock;
    boolean remoteScreenLocked;
    boolean supportsDesktopActions;
    JSONObject sessionPermissions;
    boolean supportsSystemSummary;
    boolean supportsChat;
    boolean supportsRecording;
    boolean supportsShowDesktop;
    boolean supportsLockScreenAction;
    boolean supportsRestartSystem;
    boolean supportsShutDownSystem;
    String hostPlatform = "";
    boolean effectMuted;
    boolean effectPrivacy;
    boolean effectLockOnDisconnect;
    boolean effectDimBuiltIn;
    final SessionMediaRoute mediaRoute;
    final List<DisplayItem> remoteDisplays = new ArrayList<>();
    long selectedDisplayId = -1;
    boolean mediaCommitted;

    SessionState(SessionActivity host) {
        mediaRoute = new SessionMediaRoute(host);
    }

    boolean screenshotHost() {
        return sessionPermissions != null && switch (hostPlatform) {
            case "macos", "windows", "linux" -> true;
            default -> false;
        };
    }

    boolean screenshotAllowed() {
        return connected && screenshotHost() && allows("view") && allows("screenshot") && !remoteScreenLocked;
    }

    boolean allows(String permission) {
        return sessionPermissions == null || sessionPermissions.optBoolean(permission);
    }

    String currentHostName() {
        return hostName.isEmpty() ? record.displayTitle() : hostName;
    }

    void connected(JSONObject ev) {
        connected = true;
        hostCanControl = ev.optBoolean("canControl", false);
        codecs = null;
        supportsLiveSettings = ev.optBoolean("liveSettings", false);
        supportsRelativeMouse = ev.optBoolean("relativeMouse", false);
        supportsTypeText = ev.optBoolean("typeText", false);
        supportsInputActions = ev.optBoolean("inputActions", false);
        supportsApplicationInputActions = ev.optBoolean("applicationInputActions", false);
        supportsRemoteAudio = ev.optBoolean("remoteAudio", false);
        supportsClipboardSync = ev.optBoolean("clipboardSync", false);
        supportsSessionEffects = ev.optBoolean("sessionEffects", false);
        supportsSessionLock = ev.optBoolean("sessionLock", false);
        supportsDisplayDimming = ev.optBoolean("displayDimming", false);
        builtInDisplayDimmable = ev.optBoolean("builtInDisplayDimmable", false);
        effectMuted = false;
        effectPrivacy = false;
        effectLockOnDisconnect = false;
        effectDimBuiltIn = false;
        supportsSessionUnlock = ev.optBoolean("sessionUnlock", false);
        remoteScreenLocked = ev.optBoolean("screenLocked", false);
        supportsDesktopActions = ev.optBoolean("desktopActions", false);
        supportsShowDesktop = ev.optBoolean("showDesktop", false);
        supportsLockScreenAction = ev.optBoolean("lockScreenAction", false);
        supportsRestartSystem = ev.optBoolean("restartSystem", false);
        supportsShutDownSystem = ev.optBoolean("shutDownSystem", false);
        hostPlatform = ev.isNull("hostPlatform") ? "" : ev.optString("hostPlatform", "");
    }
}
