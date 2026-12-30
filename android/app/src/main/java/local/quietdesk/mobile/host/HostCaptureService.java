package local.quietdesk.mobile.host;

import local.quietdesk.mobile.AppLanguage;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.graphics.Rect;
import android.media.projection.MediaProjection;
import android.media.projection.MediaProjectionManager;
import android.os.Build;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.IBinder;
import android.os.Looper;
import android.util.Base64;
import android.util.DisplayMetrics;
import android.util.Log;
import android.view.WindowManager;
import android.widget.Toast;
import java.io.File;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.concurrent.CopyOnWriteArrayList;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.account.AccountManager;
import local.quietdesk.mobile.account.SessionNotesScope;
import local.quietdesk.mobile.core.NativeBridge;
import local.quietdesk.mobile.storage.AccountHostTrustStore;
import local.quietdesk.mobile.storage.DeviceRecordStore;
import local.quietdesk.mobile.session.SessionChatPanel;
import local.quietdesk.mobile.storage.RelayNodeStore;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/**
 * Foreground MediaProjection service driving Android Host Mode (`M-WP8`).
 */
public final class HostCaptureService extends Service {
    public static final String ACTION_START = "local.quietdesk.mobile.host.START";
    public static final String ACTION_STOP = "local.quietdesk.mobile.host.STOP";
    private static final String ACTION_STOP_RECORDING = "local.quietdesk.mobile.host.STOP_RECORDING";
    public static final String EXTRA_RESULT_CODE = "result_code";
    public static final String EXTRA_RESULT_DATA = "result_data";
    public static final String EXTRA_ALLOW_CONTROL = "allow_control";
    public static final String EXTRA_AUDIO_ENABLED = "audio_enabled";
    public static final String EXTRA_PAIRING_CODE = "pairing_code";
    public static final String EXTRA_ACCOUNT_SHARING = "account_sharing";

    private static final String CHANNEL_ID = "quietdesk_host_sharing";
    private static final int NOTIFICATION_ID = 5908;
    private static final String HOST_PAIRING_RECORD_ID = "__android_local_host__";

    // Keep the template in snapshots so a recreated activity renders the
    // current app language even while the foreground service keeps running.
    record RelayStatus(int label, Object argument) {
        RelayStatus(int label) { this(label, null); }
        String text(Context context) {
            return argument == null ? context.getString(label) : context.getString(label, argument);
        }

        static RelayStatus connecting(int count) {
            return count == 0 ? new RelayStatus(R.string.host_relay_unconfigured)
                    : new RelayStatus(R.string.host_relay_count, count);
        }
    }

    public static final class HostSnapshot {
        public final boolean sharing;
        public final boolean allowControl;
        public final boolean audioEnabled;
        public final int localPort;
        public final String deviceId;
        public final String pairingCode;
        public final List<String> lanAddresses;
        final RelayStatus relaySummary;
        public final boolean viewerConnected;
        public final String viewerName;
        public final String streamSummary;
        public final String lastError;
        public final PairingApproval pairingApproval;
        public final List<AccountApproval> accountApprovals;
        public final List<MappingApproval> mappingApprovals;

        HostSnapshot(
                boolean sharing,
                boolean allowControl,
                boolean audioEnabled,
                int localPort,
                String deviceId,
                String pairingCode,
                List<String> lanAddresses,
                RelayStatus relaySummary,
                boolean viewerConnected,
                String viewerName,
                String streamSummary,
                String lastError,
                PairingApproval pairingApproval,
                List<AccountApproval> accountApprovals,
                List<MappingApproval> mappingApprovals) {
            this.sharing = sharing;
            this.allowControl = allowControl;
            this.audioEnabled = audioEnabled;
            this.localPort = localPort;
            this.deviceId = deviceId;
            this.pairingCode = pairingCode;
            this.lanAddresses = Collections.unmodifiableList(new ArrayList<>(lanAddresses));
            this.relaySummary = relaySummary;
            this.viewerConnected = viewerConnected;
            this.viewerName = viewerName;
            this.streamSummary = streamSummary;
            this.lastError = lastError;
            this.pairingApproval = pairingApproval;
            this.accountApprovals = Collections.unmodifiableList(new ArrayList<>(accountApprovals));
            this.mappingApprovals = Collections.unmodifiableList(new ArrayList<>(mappingApprovals));
        }
    }

    public record AccountVisitor(String accountID, long deviceID, String session) {}
    public record RecordingNotice(String token, boolean approved) {}
    public record SummaryPermission(String id, boolean allowed) {}
    public record PairingApproval(String id, String name, String code) {}
    public record MappingApproval(String id, String address) {}

    public record AccountApproval(String id, String deviceName, long deviceId, String mode, String accountName,
                                  AccountVisitor visitor, boolean canTrust, boolean viewOnly) {}

    private static AccountVisitor visitor(JSONObject event) {
        JSONObject data = event.optJSONObject("visitor");
        if (data == null || !"code".equals(event.optString("mode"))) return null;
        String session = data.optString("session");
        long device = data.optLong("deviceID");
        String accountID = data.optString("accountID");
        if (!HostIDListsDialog.validSession(session) || device < 100000000 || device > 999999999 ||
                device != event.optLong("deviceId") ||
                !accountID.matches("[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}")) return null;
        return new AccountVisitor(accountID, device, session);
    }

    public interface SnapshotListener {
        void onSnapshot(HostSnapshot snapshot);
    }

    private static final CopyOnWriteArrayList<SnapshotListener> LISTENERS =
            new CopyOnWriteArrayList<>();
    private static volatile HostCaptureService sActiveService = null;
    private static volatile HostSnapshot sLatestSnapshot = new HostSnapshot(
            false, true, false, 5908, "", "", Collections.emptyList(), new RelayStatus(R.string.host_relay_disabled), false, "", "", "",
            null, Collections.emptyList(), Collections.emptyList());

    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private HandlerThread pollThread;
    private Handler pollHandler;

    private MediaProjection projection;
    private ScreenSurfaceEncoder videoEncoder;
    private HostAudioPlaybackCapture audioCapture;
    private volatile long hostHandle = 0L;
    private final java.util.concurrent.atomic.AtomicBoolean idViewer = new java.util.concurrent.atomic.AtomicBoolean();

    private volatile boolean allowControl = true;
    private volatile boolean awaitingLocalConsent;
    private boolean publishedControl;
    private boolean publishedLockScreen;
    private volatile boolean audioEnabled = false;
    private HostSnapshot previousSharingOptions;
    private int localPort = 5908;
    private boolean udp;
    private String deviceId = "";
    private String pairingCode = "";
    private final List<String> lanAddresses = new ArrayList<>();
    private RelayStatus relaySummary = new RelayStatus(R.string.host_relay_unconfigured);
    public record SessionNoteConsent(String session, String account, long epoch) {}
    private volatile SessionNoteConsent sessionNoteConsent;
    public enum SessionNoteDecision { APPROVED, REVOKED }
    record NoteReceipt(SessionNoteConsent consent, SessionNoteDecision decision) {
        static NoteReceipt confirmed(NoteReceipt previous, SessionNoteConsent current, SessionNotesScope scope,
                                     String session, SessionNoteDecision decision) {
            if (current == null || !current.session().equals(session) || !current.account().equals(scope.account())
                    || current.epoch() != scope.epoch()) return previous;
            if (previous != null && previous.consent().equals(current)
                    && (previous.decision() == SessionNoteDecision.REVOKED || previous.decision() == decision)) return previous;
            return new NoteReceipt(current, decision);
        }
    }
    // Account callbacks and sharing-page reads run on the main thread.
    private NoteReceipt noteReceipt;

    public static SessionNoteConsent currentSessionNoteConsent() {
        HostCaptureService svc = sActiveService;
        return svc == null ? null : svc.sessionNoteConsent;
    }

    public static SessionNoteDecision noteDecision(SessionNoteConsent consent) {
        HostCaptureService svc = sActiveService;
        NoteReceipt receipt = svc == null ? null : svc.noteReceipt;
        return receipt != null && receipt.consent().equals(consent) ? receipt.decision() : null;
    }

    public static void recordNoteDecision(SessionNotesScope scope, String session, SessionNoteDecision decision) {
        HostCaptureService svc = sActiveService;
        if (svc == null || svc.account == null || !scope.equals(SessionNotesScope.from(svc.account.state()))) return;
        NoteReceipt next = NoteReceipt.confirmed(svc.noteReceipt, svc.sessionNoteConsent, scope, session, decision);
        if (svc.noteReceipt != next) {
            svc.noteReceipt = next;
            svc.publishSnapshot();
        }
    }

    private boolean viewerConnected = false;
    private volatile SummaryPermission summaryPermission;
    private RecordingNotice recordingNotice;
    private final SessionChatPanel chat = new SessionChatPanel();
    private String chatSessionId;
    private String viewerName = "";
    private String streamSummary = "";
    private String lastError = "";
    private AccountManager account;
    private DeviceRecordStore relayStore;
    private byte[] relayConfigurationHash;
    private PairingApproval pairingApproval;
    private final LinkedHashMap<String, AccountApproval> accountApprovals = new LinkedHashMap<>();
    private final LinkedHashMap<String, MappingApproval> mappingApprovals = new LinkedHashMap<>();
    private final AccountManager.Listener accountListener = (state, failure) -> {
        String phase = state.optString("phase");
        if (hostHandle != 0 && pairingCode.isEmpty()
                && ("loggedOut".equals(phase) || "suspended".equals(phase))) {
            stopSharingAndSelf();
        } else {
            reconcileRelayNodes();
        }
    };

    public static boolean isSharingActive() {
        HostCaptureService svc = sActiveService;
        return svc != null && svc.hostHandle != 0L;
    }

    public static boolean isRemoteControlAllowed() {
        HostCaptureService svc = sActiveService;
        return svc != null && svc.effectiveControl();
    }

    public static void refreshControlConnection() {
        HostCaptureService svc = sActiveService;
        if (svc != null) svc.mainHandler.post(() -> {
            svc.syncEffectiveControl();
            svc.updateForegroundBanner();
            svc.publishSnapshot();
        });
    }

    public static HostSnapshot currentSnapshot() {
        return sLatestSnapshot;
    }

    public static void addListener(SnapshotListener l) {
        if (l != null && !LISTENERS.contains(l)) {
            LISTENERS.add(l);
            l.onSnapshot(sLatestSnapshot);
        }
    }

    public static void removeListener(SnapshotListener l) {
        if (l != null) {
            LISTENERS.remove(l);
        }
    }

    public static void setAllowControlLive(boolean allowed) {
        HostCaptureService svc = sActiveService;
        if (svc != null) {
            svc.updateAllowControl(allowed);
        }
    }

    public static SummaryPermission currentSummaryPermission() {
        HostCaptureService svc = sActiveService;
        return svc == null ? null : svc.summaryPermission;
    }

    public static void setSummaryPermission(SummaryPermission permission, boolean allowed) {
        HostCaptureService svc = sActiveService;
        if (svc == null || svc.hostHandle == 0L) return;
        try {
            JSONObject command = new JSONObject().put("cmd", "setSummaryPermission")
                    .put("id", permission.id()).put("allowed", allowed);
            NativeBridge.hostCommand(svc.hostHandle, command.toString());
        } catch (JSONException ignored) {
        }
    }

    public static RecordingNotice currentRecordingNotice() {
        HostCaptureService svc = sActiveService;
        return svc == null ? null : svc.recordingNotice;
    }

    public static void answerRecording(RecordingNotice notice, boolean allow) {
        HostCaptureService svc = sActiveService;
        if (svc != null) svc.sendRecordingCommand(notice.token(), notice.approved() ? "stopRecording" : "decideRecording", allow);
    }

    private void sendRecordingCommand(String token, String operation, boolean allow) {
        if (hostHandle == 0 || recordingNotice == null || !recordingNotice.token().equals(token)) return;
        try {
            JSONObject command = new JSONObject().put("cmd", operation).put("token", token);
            if ("decideRecording".equals(operation)) command.put("allowed", allow);
            NativeBridge.hostCommand(hostHandle, command.toString());
        } catch (JSONException ignored) {}
    }

    public static boolean hasSessionChat() {
        HostCaptureService svc = sActiveService;
        return svc != null && svc.chatSessionId != null;
    }

    public static void closeSessionChat() {
        HostCaptureService svc = sActiveService;
        if (svc != null) svc.chat.close();
    }

    public static void showSessionChat(android.app.Activity activity) {
        HostCaptureService svc = sActiveService;
        if (svc == null || svc.chatSessionId == null) return;
        String id = svc.chatSessionId;
        svc.chat.show(activity, true, (consent, text) -> {
            if (svc.hostHandle == 0 || !id.equals(svc.chatSessionId)) return;
            try {
                JSONObject command = consent == null ? new JSONObject().put("cmd", "sendChat").put("text", text)
                        : new JSONObject().put("cmd", "chatConsent").put("allowed", consent);
                NativeBridge.hostCommand(svc.hostHandle, command.put("id", id).toString());
            } catch (JSONException ignored) {}
        });
    }

    public static void disconnectCurrentViewer() {
        HostCaptureService svc = sActiveService;
        if (svc != null && svc.hostHandle != 0L) {
            NativeBridge.hostCommand(svc.hostHandle, "{\"cmd\":\"disconnectViewer\"}");
        }
    }

    public static boolean decideAccountViewer(String id, boolean allow, boolean trust) {
        HostCaptureService svc = sActiveService;
        if (svc == null || svc.hostHandle == 0L) return false;
        AccountApproval approval = svc.accountApprovals.get(id);
        if (approval == null || (trust && !approval.canTrust())) return false;
        svc.accountApprovals.remove(id);
        try {
            JSONObject decision = new JSONObject().put("cmd", "decideAccountViewer")
                    .put("id", id).put("allow", allow).put("trust", trust);
            return new JSONObject(NativeBridge.hostCommand(svc.hostHandle, decision.toString()))
                    .optBoolean("ok");
        } catch (Exception ignored) {
            return false;
        } finally {
            svc.awaitingLocalConsent = svc.hasLocalConsent();
            svc.syncEffectiveControl();
            svc.updateForegroundBanner();
            svc.publishSnapshot();
        }
    }

    static boolean decidePairing(String id, boolean allow) {
        return pairingCommand("decidePairing", id, allow);
    }

    static boolean revokePairing(AccountHostTrustStore store, String id) {
        HostCaptureService svc = sActiveService;
        if (svc == null || svc.hostHandle == 0L) return store.revokeManualWhileStopped(id);
        return pairingCommand("revokePairing", id, null);
    }

    private static boolean pairingCommand(String operation, String id, Boolean allow) {
        HostCaptureService svc = sActiveService;
        if (svc == null || svc.hostHandle == 0L) return false;
        try {
            JSONObject command = new JSONObject().put("cmd", operation).put("id", id).put("allow", allow);
            return new JSONObject(NativeBridge.hostCommand(svc.hostHandle, command.toString())).optBoolean("ok");
        } catch (Exception error) {
            return false;
        }
    }

    static boolean revokeAccountTrust(AccountHostTrustStore store, AccountHostTrustStore.Owner owner,
                                      String id) {
        HostCaptureService svc = sActiveService;
        if (svc == null || svc.hostHandle == 0L) return store.revokeWhileStopped(owner, id);
        try {
            JSONObject command = new JSONObject().put("cmd", "revokeAccountTrust").put("id", id);
            return new JSONObject(NativeBridge.hostCommand(svc.hostHandle, command.toString()))
                    .optBoolean("ok");
        } catch (Exception error) {
            return false;
        }
    }

    public static String rotatePairingCodeLive(Context ctx) {
        DeviceRecordStore store = new DeviceRecordStore(ctx);
        HostCaptureService svc = sActiveService;
        if (svc != null && svc.hostHandle != 0L) {
            String resp = NativeBridge.hostCommand(svc.hostHandle, "{\"cmd\":\"rotatePairingCode\"}");
            try {
                JSONObject obj = new JSONObject(resp);
                if (obj.optBoolean("ok", false)) {
                    String next = obj.optString("pairingCode", "");
                    if (!next.isEmpty()) {
                        store.secrets.savePairingCode(HOST_PAIRING_RECORD_ID, next);
                        svc.pairingCode = next;
                        svc.publishSnapshot();
                        return next;
                    }
                }
            } catch (Exception ignored) {
            }
            return svc.pairingCode;
        }
        return loadOrGeneratePersistedPairingCode(store);
    }

    public static boolean decideMapping(String id, boolean allow) {
        HostCaptureService svc = sActiveService;
        if (svc == null || svc.hostHandle == 0L || svc.mappingApprovals.remove(id) == null) return false;
        try {
            JSONObject decision = new JSONObject().put("cmd", "decideMapping").put("id", id).put("allow", allow);
            return new JSONObject(NativeBridge.hostCommand(svc.hostHandle, decision.toString())).optBoolean("ok");
        } catch (JSONException ignored) {
            return false;
        } finally {
            svc.awaitingLocalConsent = svc.hasLocalConsent();
            svc.syncEffectiveControl();
            svc.updateForegroundBanner();
            svc.publishSnapshot();
        }
    }

    private boolean hasLocalConsent() {
        return pairingApproval != null || !accountApprovals.isEmpty() || !mappingApprovals.isEmpty();
    }

    public static String readPersistedPairingCode(DeviceRecordStore store) {
        String saved = store.secrets.loadPairingCode(HOST_PAIRING_RECORD_ID);
        return saved == null ? "" : saved;
    }

    public static String loadOrGeneratePersistedPairingCode(DeviceRecordStore store) {
        String saved = readPersistedPairingCode(store);
        if (!saved.isEmpty()) {
            return saved;
        }
        byte[] rnd = new byte[32];
        new java.security.SecureRandom().nextBytes(rnd);
        StringBuilder hex = new StringBuilder(64);
        for (byte b : rnd) {
            hex.append(String.format("%02x", b));
        }
        String normalized = NativeBridge.normalizePairingCode(hex.toString());
        try {
            store.secrets.savePairingCode(HOST_PAIRING_RECORD_ID, normalized);
        } catch (Exception ignored) {
        }
        return normalized;
    }

    @Override
    protected void attachBaseContext(android.content.Context base) {
        super.attachBaseContext(AppLanguage.wrap(base));
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent == null || ACTION_STOP.equals(intent.getAction())) {
            stopSharingAndSelf();
            return START_NOT_STICKY;
        }
        if (ACTION_STOP_RECORDING.equals(intent.getAction())) {
            sendRecordingCommand(intent.getStringExtra("token"), "stopRecording", false);
            return START_NOT_STICKY;
        }
        if (ACTION_START.equals(intent.getAction())) {
            int resultCode = intent.getIntExtra(EXTRA_RESULT_CODE, 0);
            Intent resultData = getParcelableIntentExtra(intent, EXTRA_RESULT_DATA);
            if (resultCode != android.app.Activity.RESULT_OK || resultData == null) {
                stopSharingAndSelf();
                return START_NOT_STICKY;
            }
            this.allowControl = intent.getBooleanExtra(EXTRA_ALLOW_CONTROL, true);
            boolean personalAssistance = intent.getBooleanExtra(HostSharingPanel.EXTRA_PERSONAL_ASSISTANCE, false);
            previousSharingOptions = personalAssistance ? sLatestSnapshot : null;
            this.audioEnabled = !personalAssistance && intent.getBooleanExtra(EXTRA_AUDIO_ENABLED, false);
            String codeExtra = intent.getStringExtra(EXTRA_PAIRING_CODE);
            startForegroundWithBanner(getString(R.string.preparing_sharing));
            startHostPipeline(resultCode, resultData, codeExtra,
                    intent.getBooleanExtra(EXTRA_ACCOUNT_SHARING, false));
        }
        return START_NOT_STICKY;
    }

    @SuppressWarnings("deprecation")
    private static Intent getParcelableIntentExtra(Intent src, String key) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            return src.getParcelableExtra(key, Intent.class);
        }
        return src.getParcelableExtra(key);
    }

    private void startHostPipeline(int resultCode, Intent resultData, String requestedCode,
                                   boolean accountSharing) {
        teardownPipeline();
        sActiveService = this;
        account = AccountManager.get(this);
        account.updateHostService(true, 0, false);

        DeviceRecordStore store = new DeviceRecordStore(this);
        String effectiveCode = requestedCode != null && !requestedCode.isEmpty() ? requestedCode
                : accountSharing ? readPersistedPairingCode(store) : loadOrGeneratePersistedPairingCode(store);

        MediaProjectionManager mgr =
                (MediaProjectionManager) getSystemService(Context.MEDIA_PROJECTION_SERVICE);
        if (mgr == null) {
            failAndStop(getString(R.string.host_projection_unsupported));
            return;
        }

        try {
            MediaProjection mp = mgr.getMediaProjection(resultCode, resultData);
            if (mp == null) {
                failAndStop(getString(R.string.host_projection_missing));
                return;
            }
            // Android 14 (API 34+) requires registering a callback BEFORE createVirtualDisplay.
            mp.registerCallback(
                    new MediaProjection.Callback() {
                        @Override
                        public void onStop() {
                            if (projection == mp) stopSharingAndSelf();
                        }
                    },
                    mainHandler);
            this.projection = mp;
        } catch (Throwable t) {
            failAndStop(getString(R.string.host_projection_failed, t.getMessage()));
            return;
        }

        int[] metrics = queryScreenMetrics();
        int screenW = metrics[0];
        int screenH = metrics[1];
        int density = metrics[2];

        try {
            JSONObject cfg = new JSONObject();
            cfg.put("deviceName", store.viewerDeviceName());
            cfg.put("deviceId", store.viewerDeviceId());
            String ownerKeyB64 = store.secrets.loadHostOwnerKeyBase64();
            if (ownerKeyB64 != null && !ownerKeyB64.isEmpty()) {
                cfg.put("ownerKeyBase64", ownerKeyB64);
            }
            cfg.put("pairingCode", effectiveCode);
            cfg.put("accountSharing", accountSharing);
            cfg.put("port", 5908);
            cfg.put("allowEphemeralFallback", true);
            cfg.put("screenWidth", screenW);
            cfg.put("screenHeight", screenH);
            publishedControl = effectiveControl();
            publishedLockScreen = QuietDeskAccessibilityService.canLockScreen();
            cfg.put("allowControl", publishedControl);
            cfg.put("lockScreenAvailable", publishedLockScreen);
            cfg.put("androidVersion", "Android " + Build.VERSION.RELEASE);
            cfg.put("audioEnabled", audioEnabled);
            cfg.put("clipboardEnabled", previousSharingOptions == null);
            if (previousSharingOptions == null) {
                cfg.put("storageDir", new File(getFilesDir(), "host_clipboard").getAbsolutePath());
            }

            JSONArray relayArr = effectiveCode.isEmpty() ? new JSONArray() : buildRelayConfigs(store);
            relayStore = store;
            relayConfigurationHash = relayDigest(relayArr);
            cfg.put("relays", relayArr);
            this.relaySummary = RelayStatus.connecting(relayArr.length());

            String startResp = NativeBridge.hostStartWithAccountTrust(
                    cfg.toString(), new AccountHostTrustStore(this));
            JSONObject resp = new JSONObject(startResp);
            if (!resp.optBoolean("ok", false)) {
                failAndStop(resp.optString("error", getString(R.string.host_start_failed)));
                return;
            }

            this.hostHandle = resp.getLong("handle");
            this.localPort = resp.getInt("localPort");
            this.udp = resp.optBoolean("udp");
            this.deviceId = resp.optString("deviceId", store.viewerDeviceId());
            this.pairingCode = resp.optString("pairingCode", effectiveCode);
            String returnedOwner = resp.optString("ownerKeyBase64", "");
            if (!returnedOwner.isEmpty()) {
                store.secrets.saveHostOwnerKeyBase64(returnedOwner);
            }
            if (!this.pairingCode.isEmpty()) {
                store.secrets.savePairingCode(HOST_PAIRING_RECORD_ID, this.pairingCode);
            }

            this.lanAddresses.clear();
            JSONArray ips = resp.optJSONArray("lanIpv4");
            if (ips != null) {
                for (int i = 0; i < ips.length(); i++) {
                    String ip = ips.optString(i, "");
                    if (!ip.isEmpty()) {
                        this.lanAddresses.add(ip);
                    }
                }
            }

            this.videoEncoder = new ScreenSurfaceEncoder(this.projection, this.hostHandle, density);
            this.videoEncoder.prepareCapture(this, screenW, screenH);
            account.updateHostService(true, localPort, udp);
            account.addListener(accountListener);
            if (hostHandle == 0L) return;
            startEventPoller();
            updateForegroundBanner();
            publishSnapshot();
        } catch (Exception e) {
            failAndStop(getString(R.string.host_start_exception, e.getMessage()));
        }
    }

    private static byte[] relayDigest(JSONArray nodes) throws Exception {
        return MessageDigest.getInstance("SHA-256").digest(nodes.toString().getBytes(StandardCharsets.UTF_8));
    }

    private void reconcileRelayNodes() {
        if (hostHandle == 0 || pairingCode.isEmpty() || relayStore == null) return;
        try {
            JSONArray relays = buildRelayConfigs(relayStore);
            byte[] digest = relayDigest(relays);
            if (Arrays.equals(digest, relayConfigurationHash)) return;
            JSONObject request = new JSONObject().put("cmd", "replaceRelays").put("relays", relays);
            JSONObject response = new JSONObject(NativeBridge.hostCommand(hostHandle, request.toString()));
            if (response.optBoolean("ok")) {
                relayConfigurationHash = digest;
                relaySummary = RelayStatus.connecting(relays.length());
                updateForegroundBanner();
                publishSnapshot();
            }
        } catch (Exception ignored) {
            // The next account snapshot retries without exposing relay configuration.
        }
    }

    private static JSONArray buildRelayConfigs(DeviceRecordStore store) {
        JSONArray arr = new JSONArray();
        for (RelayNodeStore.Resolved entry : store.relays.resolvedNodes()) {
            RelayNodeStore.RelayNode node = entry.node;
            byte[] keyBytes = hexToBytes(entry.accessKey);
            if (keyBytes == null || keyBytes.length != 32) {
                continue;
            }
            try {
                JSONObject item = new JSONObject();
                item.put("endpoint", node.endpoint);
                item.put("accessKeyBase64", Base64.encodeToString(keyBytes, Base64.NO_WRAP));
                if (!node.pinnedCertBase64.isEmpty()) {
                    item.put("pinnedCertDerBase64", node.pinnedCertBase64);
                }
                if (!node.fingerprint.isEmpty()) {
                    item.put("pinnedCertSha256Hex", node.fingerprint);
                }
                item.put("peerAssist", node.peerAssist);
                arr.put(item);
            } catch (Exception ignored) {
            }
        }
        return arr;
    }

    private static byte[] hexToBytes(String hex) {
        if (hex == null) {
            return null;
        }
        String clean = hex.trim();
        if (clean.length() != 64) {
            return null;
        }
        byte[] out = new byte[32];
        for (int i = 0; i < 32; i++) {
            int hi = Character.digit(clean.charAt(i * 2), 16);
            int lo = Character.digit(clean.charAt(i * 2 + 1), 16);
            if (hi < 0 || lo < 0) {
                return null;
            }
            out[i] = (byte) ((hi << 4) | lo);
        }
        return out;
    }

    private void startEventPoller() {
        HandlerThread ht = new HandlerThread("qd-host-events");
        ht.start();
        this.pollThread = ht;
        Handler h = new Handler(ht.getLooper());
        this.pollHandler = h;
        h.post(new Runnable() {
            @Override
            public void run() {
                long handle = hostHandle;
                if (handle == 0L) {
                    return;
                }
                pollOnce(handle);
                Handler next = pollHandler;
                if (next != null && hostHandle != 0L) {
                    next.postDelayed(this, 16L);
                }
            }
        });
    }

    private void pollOnce(long handle) {
        var power = getSystemService(android.os.PowerManager.class);
        try {
            if (videoEncoder != null) videoEncoder.recoverAv1(power);
        } catch (Exception error) {
            mainHandler.post(() -> {
                if (hostHandle == handle) failAndStop(getString(R.string.host_encoder_resume_failed, error.getMessage()));
            });
            return;
        }
        String raw = NativeBridge.hostPollEvents(handle);
        if (raw == null || raw.length() <= 2) {
            return;
        }
        boolean dirty = false;
        try {
            JSONArray arr = new JSONArray(raw);
            for (int i = 0; i < arr.length(); i++) {
                JSONObject ev = arr.optJSONObject(i);
                if (ev == null) {
                    continue;
                }
                String type = ev.optString("event", "");
                switch (type) {
                    case "encoderProbeAv1": {
                        ScreenSurfaceEncoder.probeAv1(handle, ev.optString("id"), ev.optInt("width"),
                                ev.optInt("height"), ev.optInt("fps"), ev.optInt("megabits"), power);
                        break;
                    }
                    case "encoderConfigure": {
                        if (videoEncoder != null) {
                            try {
                                long encoderGeneration = ev.optLong("generation");
                                boolean av1 = videoEncoder.configure(
                                        ev.optInt("width", 1080),
                                        ev.optInt("height", 1920),
                                        ev.optInt("fps", 30),
                                        ev.optInt("megabits", 8),
                                        encoderGeneration,
                                        ev.optBoolean("av1") && !ScreenSurfaceEncoder.thermallyConstrained(power));
                                NativeBridge.hostFinishEncoderConfigure(handle, encoderGeneration, av1);
                            } catch (Exception error) {
                                mainHandler.post(() -> {
                                    if (hostHandle == handle) failAndStop(getString(R.string.host_encoder_start_failed, error.getMessage()));
                                });
                                return;
                            }
                        }
                        break;
                    }
                    case "encoderBitrate": {
                        if (videoEncoder != null) {
                            videoEncoder.setBitrate(ev.optInt("megabits", 8));
                        }
                        break;
                    }
                    case "requestKeyFrame": {
                        if (videoEncoder != null) {
                            videoEncoder.requestKeyFrame();
                        }
                        break;
                    }
                    case "audioCapture": {
                        boolean want = ev.optBoolean("enabled", false);
                        if (want && audioEnabled && projection != null) {
                            if (audioCapture == null) {
                                audioCapture = new HostAudioPlaybackCapture(projection, handle);
                            }
                            audioCapture.start();
                        } else if (!want && audioCapture != null) {
                            audioCapture.stop();
                            audioCapture = null;
                        }
                        break;
                    }
                    case "viewerConnected": {
                        viewerConnected = true;
                        viewerName = getString(R.string.host_remote_device);
                        dirty = true;
                        mainHandler.post(this::updateForegroundBanner);
                        break;
                    }
                    case "viewerIdentity": {
                        viewerConnected = true;
                        idViewer.set(ev.optBoolean("idMode"));
                        viewerName = ev.optString("name", getString(R.string.host_remote_device));
                        dirty = true;
                        mainHandler.post(this::updateForegroundBanner);
                        break;
                    }
                    case "sessionNoteConsent": {
                        JSONObject scope = ev.getJSONObject("scope");
                        sessionNoteConsent = new SessionNoteConsent(scope.getString("session"),
                                scope.getString("account"), scope.getLong("directoryEpoch"));
                        dirty = true;
                        break;
                    }
                    case "streaming": {
                        streamSummary = ev.optInt("width", 0)
                                + "×"
                                + ev.optInt("height", 0)
                                + " · "
                                + ev.optInt("fps", 30)
                                + " FPS · "
                                + ev.optInt("megabits", 8)
                                + " Mbps";
                        dirty = true;
                        break;
                    }
                    case "recordingConsent": {
                        mainHandler.post(() -> {
                            if (hostHandle != handle) return;
                            String state = ev.optString("state");
                            recordingNotice = "stopped".equals(state) ? null
                                    : new RecordingNotice(ev.optString("token"), "approved".equals(state));
                            updateForegroundBanner();
                            publishSnapshot();
                        });
                        break;
                    }
                    case "chatAvailable": {
                        mainHandler.post(() -> {
                            if (hostHandle != handle) return;
                            chat.reset();
                            chatSessionId = ev.optBoolean("supported") ? ev.optString("id") : null;
                            publishSnapshot();
                        });
                        break;
                    }
                    case "chatPeer", "chatLocal", "chatText": {
                        mainHandler.post(() -> { if (hostHandle == handle) chat.receive(ev); });
                        break;
                    }
                    case "summaryPermission": {
                        summaryPermission = ev.optBoolean("supported")
                                ? new SummaryPermission(ev.getString("id"), ev.getBoolean("allowed")) : null;
                        dirty = true;
                        break;
                    }
                    case "viewerDisconnected": {
                        sessionNoteConsent = null;
                        mainHandler.post(() -> {
                            chatSessionId = null;
                            chat.reset();
                            recordingNotice = null;
                            updateForegroundBanner();
                            publishSnapshot();
                        });
                        summaryPermission = null;
                        if (idViewer.getAndSet(false)) mainHandler.post(this::lockAfterIDSession);
                        viewerConnected = false;
                        viewerName = "";
                        streamSummary = "";
                        QuietDeskAccessibilityService.cancelActiveGesture();
                        if (audioCapture != null) {
                            audioCapture.stop();
                            audioCapture = null;
                        }
                        dirty = true;
                        mainHandler.post(this::updateForegroundBanner);
                        break;
                    }
                    case "pairingApproval":
                    case "pairingApprovalDismissed": {
                        String id = ev.getString("id");
                        PairingApproval request = "pairingApproval".equals(type)
                                ? new PairingApproval(id, ev.getString("name"), ev.getString("code"))
                                : null;
                        if (request != null) {
                            awaitingLocalConsent = true;
                            QuietDeskAccessibilityService.cancelActiveGesture();
                        }
                        mainHandler.post(() -> {
                            if (hostHandle != handle) return;
                            if (request != null || (pairingApproval != null && id.equals(pairingApproval.id()))) {
                                pairingApproval = request;
                            }
                            awaitingLocalConsent = hasLocalConsent();
                            syncEffectiveControl();
                            updateForegroundBanner();
                            publishSnapshot();
                        });
                        break;
                    }
                    case "pairingTrustSaveFailed": {
                        mainHandler.post(() -> {
                            if (hostHandle != handle) return;
                            Toast.makeText(this, getString(R.string.host_manual_save_failed), Toast.LENGTH_LONG).show();
                        });
                        break;
                    }
                    case "accountApproval":
                    case "accountApprovalDismissed": {
                        String id = ev.getString("id");
                        AccountApproval request = "accountApproval".equals(type)
                                ? new AccountApproval(id, ev.getString("deviceName"), ev.getLong("deviceId"),
                                        ev.optString("mode", "account"), ev.optString("account"),
                                        visitor(ev), ev.optBoolean("canTrust"), ev.optBoolean("viewOnly")) : null;
                        if (request != null) {
                            awaitingLocalConsent = true;
                            QuietDeskAccessibilityService.cancelActiveGesture();
                        }
                        mainHandler.post(() -> {
                            if (hostHandle != handle) return;
                            if (request == null) accountApprovals.remove(id);
                            else accountApprovals.put(id, request);
                            awaitingLocalConsent = hasLocalConsent();
                            syncEffectiveControl();
                            updateForegroundBanner();
                            publishSnapshot();
                        });
                        break;
                    }
                    case "mappingApproval":
                    case "mappingApprovalDismissed": {
                        String id = ev.getString("id");
                        MappingApproval request = null;
                        if ("mappingApproval".equals(type)) {
                            String host = ev.getString("host");
                            int port = ev.getInt("port");
                            request = new MappingApproval(id, (host.contains(":") ? "[" + host + "]" : host) + ":" + port);
                            awaitingLocalConsent = true;
                            QuietDeskAccessibilityService.cancelActiveGesture();
                        }
                        MappingApproval approval = request;
                        mainHandler.post(() -> {
                            if (hostHandle != handle) return;
                            if (approval == null) mappingApprovals.remove(id);
                            else mappingApprovals.put(id, approval);
                            awaitingLocalConsent = hasLocalConsent();
                            syncEffectiveControl();
                            updateForegroundBanner();
                            publishSnapshot();
                        });
                        break;
                    }
                    case "accountTrustSaveFailed": {
                        mainHandler.post(() -> {
                            if (hostHandle == handle) android.widget.Toast.makeText(this,
                                    getString(R.string.host_trust_save_failed), android.widget.Toast.LENGTH_LONG).show();
                        });
                        break;
                    }
                    case "udpAvailability": {
                        boolean available = ev.getBoolean("available");
                        mainHandler.post(() -> {
                            if (hostHandle == handle && account != null) {
                                udp = available;
                                account.updateHostService(true, localPort, udp);
                            }
                        });
                        break;
                    }
                    case "relayStatus": {
                        String st = ev.optString("state", "");
                        if ("online".equals(st)) {
                            relaySummary = new RelayStatus(R.string.host_relay_online, ev.optString("endpoint", ""));
                        } else if ("connecting".equals(st)) {
                            relaySummary = new RelayStatus(R.string.host_relay_connecting);
                        } else {
                            relaySummary = new RelayStatus(R.string.host_relay_retry, ev.optString("error", ""));
                        }
                        dirty = true;
                        break;
                    }
                    case "relayPeerPath": {
                        String path = ev.optString("path", "");
                        if ("directLan".equals(path) || "directP2p".equals(path)) {
                            relaySummary = new RelayStatus(R.string.host_relay_direct);
                            dirty = true;
                        }
                        break;
                    }
                    case "powerAction": {
                        String id = ev.getString("id");
                        mainHandler.post(() -> executePowerAction(handle, id));
                        break;
                    }
                    case "injectGesture":
                    case "globalAction":
                    case "typeText":
                    case "keyAction": {
                        mainHandler.post(() -> dispatchControlEvent(handle, ev));
                        break;
                    }
                    case "fileOffer": {
                        // Automatically accept explicitly authorized incoming host files into app storage.
                        NativeBridge.hostCommand(handle, "{\"cmd\":\"respondFileOffer\",\"accept\":true}");
                        break;
                    }
                    default:
                        break;
                }
            }
        } catch (Exception ignored) {
        }
        if (dirty) {
            publishSnapshot();
        }
    }

    private void updateAllowControl(boolean allowed) {
        this.allowControl = allowed;
        if (!allowed) {
            QuietDeskAccessibilityService.cancelActiveGesture();
        }
        syncEffectiveControl();
        updateForegroundBanner();
        publishSnapshot();
    }

    private boolean effectiveControl() {
        return allowControl && !awaitingLocalConsent && QuietDeskAccessibilityService.isServiceConnected();
    }

    private void syncEffectiveControl() {
        boolean enabled = effectiveControl();
        boolean lock = QuietDeskAccessibilityService.canLockScreen();
        if (hostHandle == 0L || (enabled == publishedControl && lock == publishedLockScreen)) return;
        publishedControl = enabled;
        publishedLockScreen = lock;
        NativeBridge.hostCommand(hostHandle, "{\"cmd\":\"setAllowControl\",\"allowed\":" + enabled
                + ",\"lockScreenAvailable\":" + lock + "}");
    }

    private void dispatchControlEvent(long handle, JSONObject event) {
        if (hostHandle != handle) return;
        if ("injectGesture".equals(event.optString("event")) && "cancel".equals(event.optString("kind"))) {
            QuietDeskAccessibilityService.cancelActiveGesture();
            return;
        }
        try {
            if (event.has("sessionID")) {
                JSONObject authorization = new JSONObject().put("cmd", "authorizeControlEvent")
                        .put("sessionId", event.getString("sessionID")).put("revision", event.getLong("permissionRevision"));
                if (!new JSONObject(NativeBridge.hostCommand(handle, authorization.toString())).optBoolean("ok")) return;
            }
            QuietDeskAccessibilityService.dispatchHostControlEvent(event);
        } catch (JSONException ignored) {
        }
    }

    private void executePowerAction(long handle, String id) {
        if (hostHandle != handle) return;
        String outcome = "denied";
        try {
            JSONObject claim = new JSONObject().put("cmd", "claimPowerAction").put("id", id);
            if (new JSONObject(NativeBridge.hostCommand(handle, claim.toString())).optBoolean("ok")) {
                outcome = QuietDeskAccessibilityService.submitRemoteLockScreen();
            }
            JSONObject completion = new JSONObject().put("cmd", "completePowerAction")
                    .put("id", id).put("outcome", outcome);
            NativeBridge.hostCommand(handle, completion.toString());
        } catch (JSONException ignored) {
            // The host waits for a bounded interval, then reports an unconfirmed result.
        }
    }

    private int[] queryScreenMetrics() {
        DisplayMetrics dm = getResources().getDisplayMetrics();
        int density = Math.max(120, dm.densityDpi);
        WindowManager wm = (WindowManager) getSystemService(Context.WINDOW_SERVICE);
        if (wm != null) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                Rect b = wm.getCurrentWindowMetrics().getBounds();
                if (b.width() > 0 && b.height() > 0) {
                    return new int[]{b.width(), b.height(), density};
                }
            } else {
                DisplayMetrics real = new DisplayMetrics();
                wm.getDefaultDisplay().getRealMetrics(real);
                if (real.widthPixels > 0 && real.heightPixels > 0) {
                    return new int[]{real.widthPixels, real.heightPixels, real.densityDpi};
                }
            }
        }
        return new int[]{Math.max(480, dm.widthPixels), Math.max(800, dm.heightPixels), density};
    }

    private void startForegroundWithBanner(String text) {
        ensureChannel();
        Notification notif = buildNotification(text);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                    NOTIFICATION_ID,
                    notif,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION);
        } else {
            startForeground(NOTIFICATION_ID, notif);
        }
    }

    private void updateForegroundBanner() {
        if (hostHandle == 0L) {
            return;
        }
        String text = recordingNotice != null
                ? (recordingNotice.approved() ? getString(R.string.recording_approved) : getString(R.string.recording_pending))
                : hasLocalConsent() ? getString(R.string.pending_notification)
                : viewerConnected
                ? getString(effectiveControl() ? R.string.viewer_control_notification : R.string.viewer_only_notification, viewerName)
                : getString(R.string.wait_port, localPort);
        NotificationManager nm = getSystemService(NotificationManager.class);
        if (nm != null) {
            nm.notify(NOTIFICATION_ID, buildNotification(text));
        }
    }

    private Notification buildNotification(String subtitle) {
        Intent openIntent = local.quietdesk.mobile.MainActivity.shareIntent(this, false);
        int piFlags = PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE;
        PendingIntent openPi = PendingIntent.getActivity(this, 1, openIntent, piFlags);

        Intent stopIntent = new Intent(this, HostCaptureService.class);
        stopIntent.setAction(ACTION_STOP);
        PendingIntent stopPi = PendingIntent.getService(this, 2, stopIntent, piFlags);

        Notification.Builder builder = new Notification.Builder(this, CHANNEL_ID)
                .setSmallIcon(R.drawable.quietdesk_notification)
                .setContentTitle(getString(R.string.sharing_notification))
                .setContentText(subtitle)
                .setOngoing(true)
                .setContentIntent(openPi)
                .addAction(
                        new Notification.Action.Builder(
                                        null, getString(R.string.stop_notification), stopPi)
                                .build());
        if (recordingNotice != null && recordingNotice.approved()) {
            Intent end = new Intent(this, HostCaptureService.class).setAction(ACTION_STOP_RECORDING)
                    .putExtra("token", recordingNotice.token());
            PendingIntent endRecording = PendingIntent.getService(this, 3, end, piFlags);
            builder.addAction(new Notification.Action.Builder(null, getString(R.string.stop_recording), endRecording).build());
        }
        return builder.build();
    }

    private void ensureChannel() {
        NotificationManager nm = getSystemService(NotificationManager.class);
        if (nm == null) {
            return;
        }
        NotificationChannel ch = new NotificationChannel(
                CHANNEL_ID,
                getString(R.string.sharing_channel),
                NotificationManager.IMPORTANCE_LOW);
        ch.setDescription(getString(R.string.host_notification_description));
        nm.createNotificationChannel(ch);
    }

    private void failAndStop(String err) {
        this.lastError = err == null ? getString(R.string.host_unknown_error) : err;
        teardownPipeline();
        publishSnapshot();
        stopForeground(STOP_FOREGROUND_REMOVE);
        stopSelf();
    }

    private void stopSharingAndSelf() {
        this.lastError = "";
        teardownPipeline();
        publishSnapshot();
        stopForeground(STOP_FOREGROUND_REMOVE);
        stopSelf();
    }

    private void teardownPipeline() {
        if (idViewer.getAndSet(false)) lockAfterIDSession();
        QuietDeskAccessibilityService.cancelActiveGesture();
        Handler ph = pollHandler;
        pollHandler = null;
        if (ph != null) {
            ph.removeCallbacksAndMessages(null);
        }
        HandlerThread pt = pollThread;
        pollThread = null;
        if (pt != null) {
            pt.quitSafely();
        }
        if (audioCapture != null) {
            audioCapture.stop();
            audioCapture = null;
        }
        if (videoEncoder != null) {
            videoEncoder.releaseAll();
            videoEncoder = null;
        }
        long handle = hostHandle;
        hostHandle = 0L;
        if (handle != 0L) {
            NativeBridge.hostStop(handle);
        }
        MediaProjection previous = projection;
        projection = null;
        if (previous != null) {
            try {
                previous.stop();
            } catch (Exception ignored) {
            }
        }
        pairingApproval = null;
        accountApprovals.clear();
        mappingApprovals.clear();
        awaitingLocalConsent = false;
        if (account != null) {
            account.removeListener(accountListener);
            account.updateHostService(false, 0, false);
            account = null;
        }
        sessionNoteConsent = null;
        viewerConnected = false;
        viewerName = "";
        streamSummary = "";
        if (sActiveService == this) {
            sActiveService = null;
        }
    }

    private void lockAfterIDSession() {
        JSONObject settings = account == null ? null : account.state().optJSONObject("idConnect");
        if (settings != null && settings.optBoolean("lockAfterSession")) {
            QuietDeskAccessibilityService.lockScreenAfterIDSession();
        }
    }

    private void publishSnapshot() {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            mainHandler.post(this::publishSnapshot);
            return;
        }
        boolean sharing = hostHandle != 0L;
        HostSnapshot defaults = sharing ? null : previousSharingOptions;
        HostSnapshot snap = new HostSnapshot(
                sharing,
                defaults == null ? allowControl : defaults.allowControl,
                defaults == null ? audioEnabled : defaults.audioEnabled,
                localPort,
                deviceId,
                pairingCode,
                lanAddresses,
                relaySummary,
                viewerConnected,
                viewerName,
                streamSummary,
                lastError,
                pairingApproval,
                new ArrayList<>(accountApprovals.values()),
                new ArrayList<>(mappingApprovals.values()));
        sLatestSnapshot = snap;
        mainHandler.post(() -> {
            for (SnapshotListener l : LISTENERS) {
                l.onSnapshot(snap);
            }
        });
    }

    @Override
    public void onDestroy() {
        teardownPipeline();
        publishSnapshot();
        super.onDestroy();
    }
}
