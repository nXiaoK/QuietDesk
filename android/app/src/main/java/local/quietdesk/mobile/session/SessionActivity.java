package local.quietdesk.mobile.session;

import local.quietdesk.mobile.AppLanguage;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.BroadcastReceiver;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.ActivityInfo;
import android.content.res.ColorStateList;
import android.content.res.Configuration;
import android.database.Cursor;
import android.graphics.Insets;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.InsetDrawable;
import android.graphics.drawable.RippleDrawable;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.provider.DocumentsContract;
import android.provider.OpenableColumns;
import android.text.InputType;
import android.text.TextUtils;
import android.util.TypedValue;
import android.view.DisplayCutout;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.MotionEvent;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.view.ViewConfiguration;
import android.view.WindowInsets;
import android.view.WindowInsetsController;
import android.view.WindowManager;
import android.view.inputmethod.InputMethodManager;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.ImageView;
import android.widget.ScrollView;
import android.widget.LinearLayout;
import android.widget.HorizontalScrollView;
import android.widget.RadioButton;
import android.widget.SeekBar;
import android.widget.TextView;
import android.widget.Toast;
import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import local.quietdesk.mobile.DiagnosticReport;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.core.NativeBridge;
import local.quietdesk.mobile.account.AccountAddress;
import local.quietdesk.mobile.account.AccountManager;
import local.quietdesk.mobile.storage.DeviceRecord;
import local.quietdesk.mobile.storage.DeviceRecordStore;
import local.quietdesk.mobile.storage.RelayNodeStore;
import local.quietdesk.mobile.storage.SecureCredentialStore;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/**
 * Fullscreen remote desktop viewer Activity hosting SurfaceView hardware video decoding,
 * dual touch modes (Trackpad + Direct Touch), local instant CursorShape overlay,
 * sticky modifier & special-key bar, IME `typeTextV1` routing, Opus 48 kHz audio playout,
 * multi-display switching, session effects/unlock, and on-demand clipboard/file transfer.
 */
public final class SessionActivity extends Activity implements TouchInputController.Callback {
    public static final String EXTRA_ACCOUNT_NID = "account_nid";
    public static final String EXTRA_ACCOUNT_NAME = "account_name";
    private static final String EXTRA_ACCOUNT_LAUNCH = "account_launch";
    private record IDLaunch(String token, String secret) {}
    private static final java.util.concurrent.atomic.AtomicReference<IDLaunch> idLaunch = new java.util.concurrent.atomic.AtomicReference<>();
    private String accountSecret;
    private AlertDialog accountPINDialog;
    private boolean accountViewer;
    private String teamOrganization;
    private String teamMachine;
    private String teamOwner;
    private long teamEpoch;

    public static void launchTeam(Activity activity, String organization, String machine, String name, String owner, long epoch) {
        activity.startActivity(new Intent(activity, SessionActivity.class).putExtra("team_organization", organization)
                .putExtra("team_machine", machine).putExtra("team_owner", owner).putExtra("team_epoch", epoch)
                .putExtra(EXTRA_ACCOUNT_NAME, name));
    }

    private boolean teamScopeCurrent() {
        JSONObject state = AccountManager.get(this).state();
        JSONObject owner = state.optJSONObject("account");
        return owner != null && "loggedIn".equals(state.optString("phase"))
                && java.util.Objects.equals(teamOwner, owner.optString("id")) && teamEpoch == state.optLong("directoryEpoch");
    }
    public static final String EXTRA_RECORD_ID = "record_id";

    private static volatile int activeSessionCount = 0;
    private static volatile long lastSessionEndedElapsedMs = 0L;

    public static void launchAccount(Activity activity, int nid, String name, String recordId, String secret) {
        Intent intent = new Intent(activity, SessionActivity.class)
                .putExtra(EXTRA_ACCOUNT_NID, nid).putExtra(EXTRA_ACCOUNT_NAME, name).putExtra(EXTRA_RECORD_ID, recordId);
        if (secret != null) {
            String token = java.util.UUID.randomUUID().toString();
            idLaunch.set(new IDLaunch(token, secret));
            intent.putExtra(EXTRA_ACCOUNT_LAUNCH, token);
            new Handler(Looper.getMainLooper()).postDelayed(() -> {
                IDLaunch pending = idLaunch.get();
                if (pending != null && token.equals(pending.token())) idLaunch.compareAndSet(pending, null);
            }, 30_000);
        }
        activity.startActivity(intent);
    }

    public static boolean isAnySessionActive() {
        return activeSessionCount > 0;
    }

    public static long lastSessionEndedElapsedMs() {
        return lastSessionEndedElapsedMs;
    }
    private static final int REQ_PICK_SEND_FILES = 401;
    private static final int REQ_PICK_SAVE_FILES = 402;
    private static final int REQ_PICK_SCREENSHOT = 403;
    private ArrayList<String> receivedFiles;
    private ArrayList<String> exportingFiles;
    private boolean savingReceivedFiles;
    private enum BitratePreset {
        SMOOTH("流畅", 4, "android.smooth"),
        HD("高清", 8, "android.hd"),
        ULTRA_HD("超清", 15, "android.ultraHD"),
        ORIGINAL("原画", 30, "android.original");

        final String title;
        final long megabits;
        final String id;

        BitratePreset(String title, long megabits, String id) {
            this.title = title;
            this.megabits = megabits;
            this.id = id;
        }
    }

    private static final long FLAG_CONTROL = (1L << 18) | 0x01L;
    private static final long FLAG_SHIFT = (1L << 17) | 0x02L;
    private static final long FLAG_OPTION = (1L << 19) | 0x20L;
    private static final long FLAG_COMMAND = (1L << 20) | 0x08L;
    private static final long FLAG_WINDOWS = (1L << 20) | 0x10L;
    private static final long[] WINDOWS_VIRTUAL_MODIFIERS = {FLAG_CONTROL, FLAG_SHIFT, FLAG_OPTION, FLAG_WINDOWS};
    private static final int[] WINDOWS_VIRTUAL_MODIFIER_KEYS = {0x3B, 0x38, 0x3A, 0x36};

    private static final class DisplayItem {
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

    private DeviceRecordStore store;
    private DeviceRecord record;
    private long sessionHandle;
    private boolean started;
    private Thread decoderProbe;
    private Runnable pendingNativeStart;
    private long approvalHandle;
    private String approvalComparisonCode;
    private boolean comparisonConfirmed;
    private SecureCredentialStore.ApprovedConnection pendingApprovedConnection;
    private VideoSurfaceDecoder decoder;
    private SessionAudio sessionAudio;
    private TextView talkButton;
    private static final int TALK_MIC_REQUEST = 370;
    private JSONObject collaborationCapabilities;
    private TouchInputController touchController;
    private LinearLayout gameKeys;
    private boolean gameKeysEnabled;
    private final Set<Integer> heldGameKeys = new HashSet<>();
    private CollaborationSurface collaboration;

    private FrameLayout stageLayout;
    private FrameLayout zoomContainer;
    private SurfaceView surfaceView;
    private CursorOverlayView cursorView;
    private RemoteImeInput hiddenImeInput;

    private String hostName = "";
    private TextView panelStatus;
    private LinearLayout sessionRow;
    private LinearLayout bottomToolbar;
    private LinearLayout dockTools;
    private FrameLayout dockBox;
    private LinearLayout keyboardPanel;
    private LinearLayout computerKeys;
    private ScrollView computerKeyScroller;
    private Button inputMethodTab;
    private Button computerKeyboardTab;
    private PointerControlsView pointerControls;
    private VirtualMouseView virtualMouse;
    private ImageView mouseLauncher;
    private TextView draggingLabel;
    private ImageView restoreToolsBtn;
    private LinearLayout operationsBtn;
    private LinearLayout keyboardBtn;
    private LinearLayout overviewBtn;
    private LinearLayout showDesktopBtn;
    private TextView transientMessage;
    private final Runnable hideTransientMessage = () -> transientMessage.setVisibility(View.GONE);
    private boolean keyboardPanelVisible;
    private boolean computerKeyboardSelected;
    private boolean functionPage;
    private boolean combinationMode;
    private boolean expandedVirtualMouse;
    private boolean showVirtualMouse = true;
    private boolean showPointerButtons = true;
    private boolean keyboardRequested;
    private boolean keyboardVisible;
    private boolean pictureReady;
    private Button cmdModBtn;
    private Button ctrlModBtn;
    private Button optModBtn;
    private Button shiftModBtn;

    private android.widget.ScrollView centerOverlay;
    private TextView overlayTitle;
    private TextView overlayMessage;
    private Button retryButton;
    private Button returnButton;
    private Runnable retryAction;

    private int videoWidth = 1920;
    private int videoHeight = 1080;
    private long appliedLongestEdge = 1920;
    private long appliedFps = 60;
    private long appliedMbps = 12;
    private DiagnosticReport diagnosticReport;
    private double latestRttMs = -1;
    private boolean connected;
    private boolean hostCanControl;
    private boolean viewOnly;
    private boolean supportsLiveSettings;
    private boolean supportsRelativeMouse;
    private boolean supportsTypeText;
    private boolean supportsInputActions;
    private boolean supportsRemoteAudio;
    private boolean remoteAudioEnabled;
    private boolean supportsClipboardSync;
    private boolean supportsSessionEffects;
    private boolean supportsSessionLock;
    private boolean supportsDisplayDimming;
    private boolean builtInDisplayDimmable;
    private boolean supportsSessionUnlock;
    private boolean remoteScreenLocked;
    private boolean supportsDesktopActions;
    private JSONObject sessionPermissions;
    private boolean supportsSystemSummary;
    private boolean supportsChat;
    private final SessionChatPanel chat = new SessionChatPanel();
    private boolean supportsRecording;
    private TextView recordingBadge;
    private AlertDialog systemSummaryDialog;
    private boolean supportsShowDesktop;
    private boolean supportsLockScreenAction;
    private boolean supportsRestartSystem;
    private boolean supportsShutDownSystem;
    private String hostPlatform = "";
    private boolean effectMuted;
    private boolean effectPrivacy;
    private boolean effectLockOnDisconnect;
    private boolean effectDimBuiltIn;
    private SessionEffectsMemory effectsMemory;
    private String deviceMemoryKey;
    private boolean savedUnlockPending;
    private Runnable exitLockTimeout;
    private String remoteClipboardKind = "";
    private String relayPathStatus = "";
    private ConnectivityManager.NetworkCallback networkCallback;
    private String activeNetworkKey = "";
    private final List<DisplayItem> remoteDisplays = new ArrayList<>();
    private long selectedDisplayId = -1;
    private boolean mediaCommitted;
    private long lastCursorImageSeq = -1;
    private boolean hudExpanded = true;
    private boolean operationsVisible;
    private enum OperationsPage {
        ROOT("", null), DISPLAY("显示", ROOT), RESOLUTION("分辨率", DISPLAY),
        SECURITY("安全", ROOT), MORE("更多", ROOT), SYSTEM("系统快捷操作", ROOT), CONNECTION("连接详情", ROOT);

        final String title;
        final OperationsPage parent;
        OperationsPage(String title, OperationsPage parent) {
            this.title = title;
            this.parent = parent;
        }
    }
    private OperationsPage operationsPage = OperationsPage.ROOT;
    private ScrollView operationsScroll;
    private LinearLayout operationsPanel;
    private LinearLayout operationsHeader;
    private View operationsDismissLayer;
    private LinearLayout operationsContent;
    private boolean customBitrate;
    private boolean polling;

    // 0 = off, 1 = one-shot, 2 = locked
    private int stickyCmd;
    private int stickyCtrl;
    private int stickyOpt;
    private int stickyShift;

    private AccountManager relaySessionAccount;
    private String effectiveAccountRelayID = "";
    private final AccountManager.Listener relayMembership = (state, failure) -> {
        if (record == null || effectiveAccountRelayID.isEmpty() || (sessionHandle == 0 && approvalHandle == 0)
                || store.relays.resolve(record.relayEndpoint, effectiveAccountRelayID) != null) return;
        polling = false;
        stopApproval();
        unregisterNetworkHandoffMonitor();
        if (sessionAudio != null) sessionAudio.suspend();
        stopDecoder();
        if (sessionHandle != 0) {
            NativeBridge.viewerStop(sessionHandle);
            sessionHandle = 0;
        }
        showOverlay(getString(R.string.relay_unavailable), getString(R.string.account_relay_unavailable), null, null, getString(R.string.return_action));
    };

    @Override
    protected void attachBaseContext(android.content.Context base) {
        super.attachBaseContext(AppLanguage.wrap(base));
    }

    private final Handler uiHandler = new Handler(Looper.getMainLooper());
    private final RemoteScreenshot screenshot = new RemoteScreenshot(this, uiHandler, REQ_PICK_SCREENSHOT,
            () -> refreshOperationsPage(true));
    private final BroadcastReceiver screenshotScreenOff = new BroadcastReceiver() {
        @Override public void onReceive(Context context, Intent intent) {
            screenshot.foreground(false);
            screenshot.invalidate();
        }
    };
    private boolean screenshotResumed;
    private final Runnable pollTask = new Runnable() {
        @Override
        public void run() {
            if (!polling || sessionHandle == 0) {
                return;
            }
            pollEventsOnce();
            screenshot.scopeChanged();
            uiHandler.postDelayed(this, 16);
        }
    };
    private final Runnable approvalPollTask = new Runnable() {
        @Override
        public void run() {
            if (approvalHandle == 0 || isFinishing()) return;
            if (pollApproval()) uiHandler.postDelayed(this, 150);
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        if (savedInstanceState != null) {
            receivedFiles = savedInstanceState.getStringArrayList("receivedFiles");
            exportingFiles = savedInstanceState.getStringArrayList("exportingFiles");
        }
        File directory = new File(getFilesDir(), "session_clipboard/recordings");
        File[] existingRecordings = directory.listFiles((parent, name) -> name.endsWith(".mp4"));
        if (existingRecordings != null) {
            for (File file : existingRecordings) addExportPath(file.getAbsolutePath());
        }
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);

        store = new DeviceRecordStore(this);
        int nid = getIntent().getIntExtra(EXTRA_ACCOUNT_NID, 0);
        teamOrganization = getIntent().getStringExtra("team_organization");
        teamMachine = getIntent().getStringExtra("team_machine");
        teamOwner = getIntent().getStringExtra("team_owner");
        teamEpoch = getIntent().getLongExtra("team_epoch", 0);
        if (teamOrganization != null && !teamScopeCurrent()) {
            finish();
            return;
        }
        accountViewer = teamOrganization != null || (nid >= 100000000 && nid <= 999999999);
        IDLaunch launch = idLaunch.get();
        if (accountViewer && launch != null && launch.token().equals(getIntent().getStringExtra(EXTRA_ACCOUNT_LAUNCH))
                && idLaunch.compareAndSet(launch, null)) accountSecret = launch.secret();
        record = store.findById(getIntent().getStringExtra(EXTRA_RECORD_ID));
        if (teamOrganization != null) {
            record = new DeviceRecord("", getIntent().getStringExtra(EXTRA_ACCOUNT_NAME), "organization:" + teamOrganization + "/" + teamMachine,
                    5908, "", false, 1920, 60, 12, "", "direct", "", "", 0);
        } else if (accountViewer && (record == null || AccountAddress.deviceId(record.address) != nid)) {
            record = new DeviceRecord("", getIntent().getStringExtra(EXTRA_ACCOUNT_NAME), "qd:" + nid, 5908, "",
                    false, 1920, 60, 12, "", "direct", "", "", 0);
        }
        if (record != null) {
            deviceMemoryKey = record.id.isEmpty() ? record.address : record.id;
            effectsMemory = new SessionEffectsMemory(this, deviceMemoryKey);
        }
        String pairingCode = accountViewer || record == null || record.requestApproval ? null : store.secrets.loadPairingCode(record.id);
        if (record == null || (!accountViewer && !record.requestApproval && pairingCode == null)) {
            finish();
            return;
        }

        diagnosticReport = DiagnosticReport.begin();
        activeSessionCount++;
        buildUi();
        enterImmersiveFullscreen();
        if (accountViewer || !record.requestApproval) {
            startNativeSession(pairingCode, null);
        } else {
            SecureCredentialStore.ApprovedConnection approved = store.secrets.loadApprovedConnection(record.id);
            if (approved != null) {
                startNativeSession(approved.code, approved.id);
            } else {
                startApproval();
            }
        }
        if (!accountViewer && !effectiveAccountRelayID.isEmpty()) {
            relaySessionAccount = AccountManager.get(this);
            relaySessionAccount.addListener(relayMembership);
        }
    }

    private void buildUi() {
        stageLayout = new FrameLayout(this) {
            @Override
            protected void onSizeChanged(int w, int h, int oldw, int oldh) {
                super.onSizeChanged(w, h, oldw, oldh);
                post(SessionActivity.this::applyAspectFitLayout);
            }

            @Override
            public boolean onTouchEvent(MotionEvent event) {
                return (collaboration != null && collaboration.touch(event))
                        || (touchController != null && touchController.onTouchEvent(event));
            }

            @Override
            protected boolean dispatchHoverEvent(MotionEvent event) {
                if (collaboration != null) collaboration.penLeft(event);
                return super.dispatchHoverEvent(event);
            }

            @Override
            public boolean onGenericMotionEvent(MotionEvent event) {
                return (touchController != null && touchController.onGenericMotionEvent(event))
                        || super.onGenericMotionEvent(event);
            }
        };
        stageLayout.setMotionEventSplittingEnabled(true);
        stageLayout.setBackgroundColor(SessionPalette.BG);
        stageLayout.setFocusable(true);
        stageLayout.setFocusableInTouchMode(true);

        zoomContainer = new FrameLayout(this);
        stageLayout.addView(zoomContainer, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT));

        surfaceView = new SurfaceView(this);
        zoomContainer.addView(surfaceView, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT, Gravity.CENTER));

        cursorView = new CursorOverlayView(this);
        cursorView.addOnLayoutChangeListener((view, left, top, right, bottom,
                oldLeft, oldTop, oldRight, oldBottom) -> touchController.onStageLayoutChanged());
        zoomContainer.addView(cursorView, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT, Gravity.CENTER));

        touchController = new TouchInputController(this, stageLayout, zoomContainer, cursorView, this);

        collaboration = new CollaborationSurface(this, touchController, this::canInjectControl, this::sendCommandJson);
        zoomContainer.addView(collaboration, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT, Gravity.CENTER));

        surfaceView.getHolder().addCallback(new SurfaceHolder.Callback() {
            @Override
            public void surfaceCreated(SurfaceHolder holder) {
                startDecoderIfReady(holder);
            }

            @Override
            public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {}

            @Override
            public void surfaceDestroyed(SurfaceHolder holder) {
                stopDecoder();
            }
        });

        setupHiddenImeField();
        registerReceiver(screenshotScreenOff, new IntentFilter(Intent.ACTION_SCREEN_OFF));
        buildCenterOverlay();
        buildMouseControls();
        buildVoiceControl();

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(SessionPalette.BG);
        sessionRow = new LinearLayout(this);
        root.addView(sessionRow, new LinearLayout.LayoutParams(-1, 0, 1f));
        sessionRow.addView(stageLayout);
        buildBottomToolbar(sessionRow);
        buildOperationsPanel();
        buildTransientMessage();
        buildKeyboardPanel(root);
        buildGameKeys();
        applySessionOrientation(getResources().getConfiguration());
        configureSessionInsets(root);

        setContentView(root);
        updateSessionChrome();
    }

    private String gameProfileKey() {
        return "session.gameKeys." + (record.id.isEmpty() ? record.address : record.id);
    }

    private String[] gameProfile() {
        String[] saved = GameTouchKeys.parse(getPreferences(MODE_PRIVATE)
                .getString(gameProfileKey(), GameTouchKeys.DEFAULT));
        return saved == null ? GameTouchKeys.parse(GameTouchKeys.DEFAULT) : saved;
    }

    private void buildGameKeys() {
        if (gameKeys == null) {
            gameKeys = new LinearLayout(this);
            gameKeys.setGravity(Gravity.BOTTOM);
            gameKeys.setMotionEventSplittingEnabled(true);
            FrameLayout.LayoutParams lp = new FrameLayout.LayoutParams(-1, -2, Gravity.BOTTOM);
            lp.setMargins(dp(8), 0, dp(8), dp(8));
            stageLayout.addView(gameKeys, lp);
        }
        gameKeys.removeAllViews();
        String[] labels = {"前进", "左移", "后退", "右移", "左转", "右转"};
        String[] keys = gameProfile();
        for (int index = 0; index < keys.length; index++) {
            if (index == 4) gameKeys.addView(new View(this), new LinearLayout.LayoutParams(0, 1, 1f));
            String key = keys[index];
            int code = KeyEvent.keyCodeFromString(switch (key) {
                case "LEFT", "RIGHT", "UP", "DOWN" -> "KEYCODE_DPAD_" + key;
                default -> "KEYCODE_" + key;
            });
            Button button = sessionButton(key, v -> {
                gameKey(code, true);
                gameKey(code, false);
            });
            button.setTextSize(11);
            button.setPadding(0, 0, 0, 0);
            button.setMinWidth(0);
            button.setMinimumWidth(0);
            button.setContentDescription(labels[index] + " " + key);
            button.setOnTouchListener((v, event) -> {
                switch (event.getActionMasked()) {
                    case MotionEvent.ACTION_DOWN:
                        if (event.getToolType(0) != MotionEvent.TOOL_TYPE_FINGER) return true;
                        if (gameKey(code, true)) v.setPressed(true);
                        break;
                    case MotionEvent.ACTION_UP:
                    case MotionEvent.ACTION_CANCEL:
                        gameKey(code, false);
                        v.setPressed(false);
                        break;
                    default: break;
                }
                return true;
            });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(48), 8f);
            lp.rightMargin = index == keys.length - 1 ? 0 : dp(4);
            gameKeys.addView(button, lp);
        }
        syncGameKeys();
    }

    private boolean gameKey(int code, boolean down) {
        if (down) {
            if (!canUseGameKeys() || !heldGameKeys.add(code)) return false;
        } else if (!heldGameKeys.remove(code) || !canInjectControl()) {
            return false;
        }
        sendCommandJson("{\"op\":\"androidKey\",\"keyCode\":" + code + ",\"down\":" + down + "}");
        return true;
    }

    private boolean canUseGameKeys() {
        return gameKeysEnabled && canInjectControl() && hasWindowFocus()
                && !keyboardPanelVisible && !operationsVisible && !collaboration.isDrawing();
    }

    private void clearGameKeys() {
        if (heldGameKeys.isEmpty()) return;
        heldGameKeys.clear();
        sendCommandJson("{\"op\":\"releaseInput\"}");
        for (int i = 0; i < gameKeys.getChildCount(); i++) gameKeys.getChildAt(i).setPressed(false);
    }

    private void syncGameKeys() {
        if (gameKeys == null) return;
        boolean visible = canUseGameKeys();
        if (!visible) clearGameKeys();
        gameKeys.setVisibility(visible ? View.VISIBLE : View.GONE);
    }

    private void showGameKeyProfile() {
        EditText input = new EditText(this);
        input.setSingleLine(true);
        input.setFilters(new android.text.InputFilter[] {new android.text.InputFilter.LengthFilter(64)});
        input.setText(String.join(" ", gameProfile()));
        AlertDialog dialog = new AlertDialog.Builder(this)
                .setTitle("游戏触屏键位")
                .setMessage("预览与导入（物理键位置）\n前进 左移 后退 右移 左转 右转\n可用 A–Z、0–9、UP、LEFT、DOWN、RIGHT、SPACE")
                .setView(input)
                .setNegativeButton("取消", null)
                .setNeutralButton("恢复默认", (d, w) -> saveGameProfile(null))
                .setPositiveButton("导入", null)
                .create();
        dialog.setOnShowListener(d -> dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
            String[] keys = GameTouchKeys.parse(input.getText().toString());
            if (keys == null) {
                input.setError("请输入 6 个不同的键，以空格分隔");
                return;
            }
            saveGameProfile(String.join(" ", keys));
            dialog.dismiss();
        }));
        dialog.show();
    }

    private void saveGameProfile(String keys) {
        clearGameKeys();
        getPreferences(MODE_PRIVATE).edit().putString(gameProfileKey(), keys).apply();
        buildGameKeys();
    }

    private void setupHiddenImeField() {
        hiddenImeInput = new RemoteImeInput(this, this::canForwardIme, this::handleCommittedImeText,
                key -> sendMacKeyTap(key, 0L)) {
            @Override
            public boolean onKeyPreIme(int keyCode, KeyEvent event) {
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R
                        && keyCode == KeyEvent.KEYCODE_BACK && event.getAction() == KeyEvent.ACTION_UP) {
                    keyboardRequested = false;
                    keyboardPanelVisible = false;
                    discard();
                    updateSessionChrome();
                }
                return super.onKeyPreIme(keyCode, event);
            }
        };
        hiddenImeInput.setAlpha(0f);
        FrameLayout.LayoutParams imeLp = new FrameLayout.LayoutParams(dp(2), dp(2), Gravity.TOP | Gravity.START);
        stageLayout.addView(hiddenImeInput, imeLp);
    }

    private boolean canForwardIme() {
        return canInjectControl() && keyboardPanelVisible && !computerKeyboardSelected
                && hasWindowFocus() && hiddenImeInput.hasFocus();
    }

    private void discardImeText() {
        if (hiddenImeInput != null) hiddenImeInput.discard();
    }

    private void configureSessionInsets(LinearLayout root) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            getWindow().setDecorFitsSystemWindows(false);
        }
        root.setOnApplyWindowInsetsListener((view, insets) -> {
            DisplayCutout cutout = insets.getDisplayCutout();
            int top = cutout == null ? 0 : cutout.getSafeInsetTop();
            int left = cutout == null ? 0 : cutout.getSafeInsetLeft();
            int right = cutout == null ? 0 : cutout.getSafeInsetRight();
            int bottom = cutout == null ? 0 : cutout.getSafeInsetBottom();
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                boolean visible = insets.isVisible(WindowInsets.Type.ime());
                if (keyboardVisible != visible) {
                    keyboardVisible = visible;
                    if (!visible) {
                        keyboardRequested = false;
                        if (!computerKeyboardSelected) {
                            keyboardPanelVisible = false;
                            discardImeText();
                            if (hiddenImeInput.hasFocus()) stageLayout.requestFocus();
                        }
                    }
                    updateSessionChrome();
                }
                Insets ime = insets.getInsets(WindowInsets.Type.ime());
                bottom = Math.max(bottom, ime.bottom);
            }
            view.setPadding(left, top, right, bottom);
            return insets;
        });
    }

    /**
     * Leaves the session and says whether the host locked, when "lock on disconnect" is on. The host locks by
     * itself after the connection is gone, so the lock is asked for and acknowledged before leaving.
     */
    private void finishReportingLock() {
        if (exitLockTimeout != null) return;
        if (!connected || !supportsSessionLock || !effectLockOnDisconnect) {
            finish();
            return;
        }
        if (!sendDesktopAction("lockScreen")) {
            finishWithLockReport("已断开。被控端会在断开后自行锁屏，但此连接无法确认结果；下次连接时会显示它是否处于锁屏。", false);
            return;
        }
        exitLockTimeout = () -> finishWithLockReport("已断开。未收到被控端的锁屏回执，无法确认是否已锁屏；下次连接时会显示它是否处于锁屏。", false);
        uiHandler.postDelayed(exitLockTimeout, 2000);
    }

    private void finishWithLockReport(String message, boolean confirmed) {
        if (exitLockTimeout != null) uiHandler.removeCallbacks(exitLockTimeout);
        exitLockTimeout = null;
        if (confirmed) setLockUnconfirmed(false);
        Toast.makeText(getApplicationContext(), message, Toast.LENGTH_LONG).show();
        finish();
    }

    private void setLockUnconfirmed(boolean unconfirmed) {
        if (deviceMemoryKey == null) return;
        android.content.SharedPreferences preferences = getSharedPreferences("quietdesk_session_effects", Context.MODE_PRIVATE);
        if (unconfirmed) preferences.edit().putBoolean("lock_unconfirmed_" + deviceMemoryKey, true).apply();
        else preferences.edit().remove("lock_unconfirmed_" + deviceMemoryKey).apply();
    }

    private void requestDisconnect() {
        if (!connected) {
            finish();
            return;
        }
        new AlertDialog.Builder(this)
                .setTitle(getString(R.string.disconnect_prompt))
                .setMessage(getString(R.string.disconnect_detail, currentHostName()))
                .setNegativeButton(getString(R.string.cancel), null)
                .setPositiveButton(getString(R.string.disconnect), (dialog, which) -> finishReportingLock())
                .show();
    }

    private void buildVoiceControl() {
        talkButton = SessionWidgets.text(this, "按住说话", 14, SessionPalette.LABEL, true);
        talkButton.setGravity(Gravity.CENTER);
        talkButton.setPadding(dp(14), 0, dp(14), 0);
        talkButton.setBackground(SessionWidgets.shape(this, SessionPalette.LAUNCHER, 20));
        talkButton.setFocusable(true);
        talkButton.setVisibility(View.GONE);
        talkButton.setOnTouchListener((view, event) -> {
            switch (event.getActionMasked()) {
                case MotionEvent.ACTION_DOWN -> beginTalk();
                case MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> sessionAudio.stopTalking();
                case MotionEvent.ACTION_MOVE -> {
                    if (event.getX() < 0 || event.getX() > view.getWidth()
                            || event.getY() < 0 || event.getY() > view.getHeight()) sessionAudio.stopTalking();
                }
            }
            return true;
        });
        talkButton.setOnFocusChangeListener((view, focused) -> { if (!focused) sessionAudio.stopTalking(); });
        FrameLayout.LayoutParams params = new FrameLayout.LayoutParams(-2, dp(48), Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL);
        params.bottomMargin = dp(12);
        stageLayout.addView(talkButton, params);
        sessionAudio = new SessionAudio(this, () -> sessionHandle, this::sendCommandJson, talking -> {
            talkButton.setText(talking ? "正在说话 · 松开停止" : "按住说话");
            talkButton.setSelected(talking);
        }, () -> {
            remoteAudioEnabled = false;
            refreshOperationsPage(true);
        });
    }

    private boolean voiceAllowed(String lane) {
        return connected && collaborationCapabilities != null && collaborationCapabilities.optBoolean(lane)
                && sessionPermissions != null && allows("view") && allows(lane);
    }

    private void refreshVoicePermissions() {
        boolean permitted = started && voiceAllowed("talkToHost");
        if (!permitted) sessionAudio.stopTalking();
        talkButton.setVisibility(permitted ? View.VISIBLE : View.GONE);
        if (sessionAudio.isListening() && !voiceAllowed("talkToViewer")) sessionAudio.setListening(false);
    }

    private void beginTalk() {
        if (!started || !hasWindowFocus() || !voiceAllowed("talkToHost")) return;
        if (checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) != android.content.pm.PackageManager.PERMISSION_GRANTED) {
            requestPermissions(new String[] {android.Manifest.permission.RECORD_AUDIO}, TALK_MIC_REQUEST);
            return;
        }
        if (!sessionAudio.startTalking(sessionPermissions.optLong("revision"))) {
            Toast.makeText(this, "无法开始说话，请检查麦克风和音频焦点", Toast.LENGTH_SHORT).show();
        }
    }

    private void buildBottomToolbar(LinearLayout parent) {
        bottomToolbar = new LinearLayout(this);
        bottomToolbar.setOrientation(LinearLayout.VERTICAL);
        bottomToolbar.setBackgroundColor(SessionPalette.BG);

        dockTools = new LinearLayout(this);
        dockTools.setGravity(Gravity.CENTER);
        overviewBtn = dockButton(getString(R.string.toolbar_windows), R.drawable.qd_session_overview, v -> sendDesktopAction("missionControl"));
        showDesktopBtn = dockButton(getString(R.string.toolbar_desktop), R.drawable.qd_session_desktop, v -> sendDesktopAction("showDesktop"));
        keyboardBtn = dockButton(getString(R.string.toolbar_keyboard), R.drawable.qd_session_keyboard, v -> toggleKeyboardPanel());
        operationsBtn = dockButton(getString(R.string.toolbar_operations), R.drawable.qd_session_tools, v -> toggleOperations());
        bottomToolbar.addView(dockTools);

        dockBox = new FrameLayout(this) {
            @Override
            protected void onMeasure(int widthMeasureSpec, int heightMeasureSpec) {
                int available = View.MeasureSpec.getSize(widthMeasureSpec) - getPaddingLeft() - getPaddingRight();
                boolean landscape = getResources().getConfiguration().orientation == Configuration.ORIENTATION_LANDSCAPE;
                bottomToolbar.getLayoutParams().width = landscape ? available : Math.min(dp(560), Math.max(0, available));
                super.onMeasure(widthMeasureSpec, heightMeasureSpec);
            }
        };
        dockBox.addView(bottomToolbar, new FrameLayout.LayoutParams(-1, -1, Gravity.CENTER));
        parent.addView(dockBox);
        dockBox.setVisibility(View.GONE);

        restoreToolsBtn = SessionWidgets.icon(this, R.drawable.qd_session_tools, SessionPalette.LABEL);
        restoreToolsBtn.setContentDescription("显示工具栏");
        restoreToolsBtn.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_YES);
        restoreToolsBtn.setBackground(new InsetDrawable(SessionWidgets.shape(this, SessionPalette.LAUNCHER, 20), dp(4)));
        restoreToolsBtn.setPadding(dp(12), dp(12), dp(12), dp(12));
        restoreToolsBtn.setOnClickListener(v -> setToolsExpanded(true));
        FrameLayout.LayoutParams restoreParams = new FrameLayout.LayoutParams(dp(48), dp(48), Gravity.BOTTOM | Gravity.END);
        restoreParams.setMargins(dp(12), 0, dp(12), dp(12));
        stageLayout.addView(restoreToolsBtn, restoreParams);
    }

    private void applySessionOrientation(Configuration configuration) {
        boolean landscape = configuration.orientation == Configuration.ORIENTATION_LANDSCAPE;
        sessionRow.setOrientation(landscape ? LinearLayout.HORIZONTAL : LinearLayout.VERTICAL);
        stageLayout.setLayoutParams(landscape
                ? new LinearLayout.LayoutParams(0, -1, 1f)
                : new LinearLayout.LayoutParams(-1, 0, 1f));
        dockBox.setLayoutParams(landscape
                ? new LinearLayout.LayoutParams(dp(84), -1)
                : new LinearLayout.LayoutParams(-1, dp(configuration.fontScale > 1.3f ? 80 : 58)));
        dockTools.setOrientation(landscape ? LinearLayout.VERTICAL : LinearLayout.HORIZONTAL);
        dockTools.removeAllViews();
        LinearLayout[] orderedTools = landscape
                ? new LinearLayout[] {operationsBtn, keyboardBtn, showDesktopBtn, overviewBtn}
                : new LinearLayout[] {overviewBtn, showDesktopBtn, keyboardBtn, operationsBtn};
        for (LinearLayout tool : orderedTools) {
            dockTools.addView(tool, landscape
                    ? new LinearLayout.LayoutParams(-1, 0, 1f)
                    : new LinearLayout.LayoutParams(0, -1, 1f));
        }
        dockTools.setLayoutParams(new LinearLayout.LayoutParams(-1, -1));
        if (operationsScroll != null) layoutOperationsPanel();
    }

    @Override
    public void onConfigurationChanged(Configuration configuration) {
        super.onConfigurationChanged(configuration);
        if (sessionRow != null) {
            discardImeText();
            clearGameKeys();
            collaboration.cancelGesture();
            sessionAudio.stopTalking();
            touchController.cancelInteractions();
            virtualMouse.cancel();
            virtualMouse.setTranslationX(0);
            virtualMouse.setTranslationY(0);
            touchController.releasePointerCaptureIfHeld();
            applySessionOrientation(configuration);
            buildComputerKeys(functionPage);
            if (expandedVirtualMouse) virtualMouse.post(virtualMouse::positionPointer);
            enterImmersiveFullscreen();
        }
    }

    private void rotateSession() {
        boolean landscape = getResources().getConfiguration().orientation == Configuration.ORIENTATION_LANDSCAPE;
        setRequestedOrientation(landscape
                ? ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT
                : ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE);
    }

    private void buildMouseControls() {
        pointerControls = new PointerControlsView(this, touchController::clickMouseButton, touchController::rollMouseWheel);
        stageLayout.addView(pointerControls, new FrameLayout.LayoutParams(-1, -1));
        virtualMouse = new VirtualMouseView(this, new VirtualMouseView.Actions() {
            @Override public float[] clamp(float x, float y) {
                return touchController.clampStagePoint(x, y);
            }
            @Override public void move(float x, float y, boolean dragging) {
                touchController.movePointerToStagePoint(x, y, dragging);
            }
            @Override public void button(int button, boolean down) {
                touchController.setMouseButtonDown(button, down);
            }
            @Override public void wheel(int lines) { touchController.rollMouseWheel(lines); }
            @Override public void close() {
                virtualMouse.cancel();
                expandedVirtualMouse = false;
                updateMouseControls();
            }
        });
        FrameLayout.LayoutParams mouseParams = new FrameLayout.LayoutParams(dp(124), dp(186), Gravity.END | Gravity.CENTER_VERTICAL);
        mouseParams.rightMargin = dp(8);
        mouseParams.bottomMargin = dp(24);
        stageLayout.addView(virtualMouse, mouseParams);

        mouseLauncher = SessionWidgets.icon(this, R.drawable.qd_session_mouse, SessionPalette.LABEL);
        mouseLauncher.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_YES);
        mouseLauncher.setContentDescription("展开虚拟鼠标");
        mouseLauncher.setBackground(new InsetDrawable(SessionWidgets.shape(this, SessionPalette.LAUNCHER, 20), dp(4)));
        mouseLauncher.setPadding(dp(12), dp(12), dp(12), dp(12));
        mouseLauncher.setOnClickListener(v -> {
            expandedVirtualMouse = true;
            updateMouseControls();
            virtualMouse.post(virtualMouse::positionPointer);
        });
        FrameLayout.LayoutParams launcherParams = new FrameLayout.LayoutParams(dp(48), dp(48), Gravity.CENTER_VERTICAL | Gravity.END);
        launcherParams.rightMargin = dp(2);
        stageLayout.addView(mouseLauncher, launcherParams);

        draggingLabel = SessionWidgets.text(this, "拖动", 16, SessionPalette.LABEL, true);
        draggingLabel.setPadding(dp(12), dp(6), dp(12), dp(6));
        draggingLabel.setBackground(SessionWidgets.shape(this, SessionPalette.HINT, 6));
        draggingLabel.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        FrameLayout.LayoutParams draggingParams = new FrameLayout.LayoutParams(-2, -2, Gravity.TOP | Gravity.START);
        draggingParams.topMargin = dp(10);
        draggingParams.leftMargin = dp(10);
        stageLayout.addView(draggingLabel, draggingParams);
        draggingLabel.setVisibility(View.GONE);
    }

    private void updateMouseControls() {
        boolean direct = touchController.getTouchMode() == TouchInputController.MODE_DIRECT_TOUCH;
        boolean directExpanded = direct && showVirtualMouse && expandedVirtualMouse;
        boolean show = hudExpanded && canInjectControl();
        mouseLauncher.setVisibility(show && direct && showVirtualMouse && !expandedVirtualMouse ? View.VISIBLE : View.GONE);
        virtualMouse.setVisibility(show && directExpanded ? View.VISIBLE : View.GONE);
        pointerControls.setVisibility(show && !direct && showPointerButtons ? View.VISIBLE : View.GONE);
        touchController.setDirectMouseExpanded(show && directExpanded);
    }

    private void buildKeyboardPanel(LinearLayout root) {
        keyboardPanel = new LinearLayout(this);
        keyboardPanel.setOrientation(LinearLayout.VERTICAL);
        keyboardPanel.setBackgroundColor(SessionPalette.KEYBOARD_BG);
        LinearLayout tabs = new LinearLayout(this);
        tabs.setGravity(Gravity.CENTER_VERTICAL);
        tabs.setBackgroundColor(SessionPalette.KEYBOARD_TABS);
        inputMethodTab = sessionButton("输入法", v -> switchKeyboard(false));
        computerKeyboardTab = sessionButton("电脑键盘", v -> switchKeyboard(true));
        inputMethodTab.setTextSize(17);
        computerKeyboardTab.setTextSize(17);
        tabs.addView(inputMethodTab, new LinearLayout.LayoutParams(0, -1, 1f));
        tabs.addView(computerKeyboardTab, new LinearLayout.LayoutParams(0, -1, 1f));
        TextView close = SessionWidgets.text(this, "×", 26, SessionPalette.KEYBOARD_TABS, true);
        close.setGravity(Gravity.CENTER);
        close.setIncludeFontPadding(false);
        close.setContentDescription("关闭键盘");
        close.setBackground(SessionWidgets.shape(this, SessionPalette.CLOSE_DISC, 24));
        close.setOnClickListener(v -> {
            hideSoftKeyboard();
            updateSessionChrome();
        });
        FrameLayout closeTarget = new FrameLayout(this);
        closeTarget.addView(close, new FrameLayout.LayoutParams(dp(26), dp(26), Gravity.CENTER));
        tabs.addView(closeTarget, new LinearLayout.LayoutParams(dp(58), -1));
        keyboardPanel.addView(tabs, new LinearLayout.LayoutParams(-1, dp(46)));

        computerKeys = new LinearLayout(this);
        computerKeys.setOrientation(LinearLayout.VERTICAL);
        computerKeys.setPadding(dp(8), dp(8), dp(8), dp(8));
        computerKeyScroller = new ScrollView(this) {
            private float downX;
            private float downY;
            private boolean swiping;

            @Override public boolean onInterceptTouchEvent(MotionEvent event) {
                switch (event.getActionMasked()) {
                    case MotionEvent.ACTION_DOWN:
                        downX = event.getX();
                        downY = event.getY();
                        swiping = false;
                        break;
                    case MotionEvent.ACTION_MOVE:
                        float dx = event.getX() - downX;
                        float dy = event.getY() - downY;
                        if (Math.abs(dx) > ViewConfiguration.get(getContext()).getScaledTouchSlop()
                                && Math.abs(dx) > Math.abs(dy)) {
                            swiping = true;
                            return true;
                        }
                        break;
                }
                return super.onInterceptTouchEvent(event);
            }

            @Override public boolean onTouchEvent(MotionEvent event) {
                if (swiping) {
                    if (event.getActionMasked() == MotionEvent.ACTION_UP) {
                        buildComputerKeys(event.getX() < downX);
                        swiping = false;
                    } else if (event.getActionMasked() == MotionEvent.ACTION_CANCEL) {
                        swiping = false;
                    }
                    return true;
                }
                return super.onTouchEvent(event);
            }

            @Override
            protected void onMeasure(int widthMeasureSpec, int heightMeasureSpec) {
                Configuration configuration = getResources().getConfiguration();
                if (configuration.orientation == Configuration.ORIENTATION_LANDSCAPE) {
                    int heightLimit = dp(Math.max(72, configuration.screenHeightDp * 55 / 100 - 48));
                    int size = View.MeasureSpec.getMode(heightMeasureSpec) == View.MeasureSpec.UNSPECIFIED
                            ? heightLimit : Math.min(View.MeasureSpec.getSize(heightMeasureSpec), heightLimit);
                    heightMeasureSpec = View.MeasureSpec.makeMeasureSpec(size, View.MeasureSpec.AT_MOST);
                }
                super.onMeasure(widthMeasureSpec, heightMeasureSpec);
            }
        };
        computerKeyScroller.addView(computerKeys, new ScrollView.LayoutParams(-1, -2));
        keyboardPanel.addView(computerKeyScroller, new LinearLayout.LayoutParams(-1, -2));
        buildComputerKeys(false);
        root.addView(keyboardPanel, new LinearLayout.LayoutParams(-1, -2));
    }

    private void buildComputerKeys(boolean functionPage) {
        this.functionPage = functionPage;
        computerKeys.removeAllViews();
        LinearLayout modifiers = new LinearLayout(this);
        modifiers.setGravity(Gravity.CENTER_VERTICAL);
        CheckBox combinations = new CheckBox(this);
        combinations.setText("组合键模式");
        combinations.setTextSize(17);
        combinations.setTextColor(combinationMode ? SessionPalette.KEYBOARD_ACCENT : SessionPalette.COMBO_LABEL);
        combinations.setButtonTintList(ColorStateList.valueOf(combinationMode ? SessionPalette.CHECKBOX_ON : SessionPalette.CHECKBOX_BORDER));
        combinations.setChecked(combinationMode);
        combinations.setOnCheckedChangeListener((button, checked) -> {
            combinationMode = checked;
            clearAllStickyModifiers();
            buildComputerKeys(this.functionPage);
            if (checked) showCombinationToast();
        });
        modifiers.addView(combinations, new LinearLayout.LayoutParams(0, dp(keyHeight()), 2.3f));
        ctrlModBtn = desktopKeyButton("Control", v -> toggleModifier(0));
        shiftModBtn = desktopKeyButton("Shift", v -> toggleModifier(1));
        optModBtn = desktopKeyButton("Option", v -> toggleModifier(2));
        cmdModBtn = desktopKeyButton("⌘", v -> toggleModifier(3));
        for (Button button : new Button[] {ctrlModBtn, shiftModBtn, optModBtn, cmdModBtn}) {
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(keyHeight()), 1f);
            lp.leftMargin = dp(3);
            modifiers.addView(button, lp);
        }
        refreshModifierPills();
        computerKeys.addView(modifiers, new LinearLayout.LayoutParams(-1, -2));

        if (functionPage) {
            addDesktopKeyRow(new String[] {"`", "Esc", "F1", "F2", "F3", "F4", "F5", "F6"},
                    new int[] {0x32, 0x35, 0x7A, 0x78, 0x63, 0x76, 0x60, 0x61});
            addDesktopKeyRow(new String[] {"Tab", "F7", "F8", "F9", "F10", "F11", "F12"},
                    new int[] {0x30, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F});
            addDesktopKeyRow(new String[] {"Home", "End", "PgUp", "PgDn", "Del"},
                    new int[] {0x73, 0x77, 0x74, 0x79, 0x75});
            addDesktopKeyRow(new String[] {"←", "↓", "↑", "→", "Space", "Enter"},
                    new int[] {0x7B, 0x7D, 0x7E, 0x7C, 0x31, 0x24});
        } else {
            addDesktopKeyRow(new String[] {"_ -", "+ =", "{ [", "} ]", "| \\", ": ;", "\" '", "< ,", "> .", "? /"},
                    new int[] {0x1B, 0x18, 0x21, 0x1E, 0x2A, 0x29, 0x27, 0x2B, 0x2F, 0x2C});
            addDesktopKeyRow(new String[] {"1", "2", "3", "4", "5", "6", "7", "8", "9", "0"},
                    new int[] {0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19, 0x1D});
            addDesktopKeyRow(new String[] {"Q", "W", "E", "R", "T", "Y", "U", "I", "O", "P"},
                    new int[] {0x0C, 0x0D, 0x0E, 0x0F, 0x11, 0x10, 0x20, 0x22, 0x1F, 0x23});
            addDesktopKeyRow(new String[] {"A", "S", "D", "F", "G", "H", "J", "K", "L", "←"},
                    new int[] {0x00, 0x01, 0x02, 0x03, 0x05, 0x04, 0x26, 0x28, 0x25, 0x33});
            addDesktopKeyRow(new String[] {"Z", "X", "C", "V", "B", "N", "M", "Space", "Enter"},
                    new int[] {0x06, 0x07, 0x08, 0x09, 0x0B, 0x2D, 0x2E, 0x31, 0x24});
        }
        LinearLayout dots = new LinearLayout(this);
        dots.setGravity(Gravity.CENTER);
        for (int i = 0; i < 2; i++) {
            final boolean page = i == 1;
            View dot = new View(this);
            dot.setBackground(SessionWidgets.shape(this, page == functionPage ? SessionPalette.PAGE_DOT_ON : SessionPalette.PAGE_DOT_OFF, 2));
            FrameLayout target = new FrameLayout(this);
            target.setContentDescription(page ? "键盘第二页" : "键盘第一页");
            target.setSelected(page == functionPage);
            target.setOnClickListener(v -> buildComputerKeys(page));
            target.addView(dot, new FrameLayout.LayoutParams(dp(18), dp(4), Gravity.CENTER));
            LinearLayout.LayoutParams targetParams = new LinearLayout.LayoutParams(dp(48), dp(48));
            if (i != 0) targetParams.leftMargin = -dp(22);
            dots.addView(target, targetParams);
        }
        computerKeys.addView(dots);
    }

    private int keyHeight() {
        return getResources().getConfiguration().orientation == Configuration.ORIENTATION_LANDSCAPE ? 30 : 46;
    }

    private void addDesktopKeyRow(String[] labels, int[] codes) {
        LinearLayout row = new LinearLayout(this);
        for (int i = 0; i < labels.length; i++) {
            int code = codes[i];
            Button button = desktopKeyButton(labels[i], v -> sendDesktopKeyboardKey(code));
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(keyHeight()), labels[i].length() >= 4 ? 2f : 1f);
            if (i > 0) lp.leftMargin = dp(6);
            row.addView(button, lp);
        }
        LinearLayout.LayoutParams rowParams = new LinearLayout.LayoutParams(-1, -2);
        rowParams.topMargin = dp(6);
        computerKeys.addView(row, rowParams);
    }

    private Button desktopKeyButton(String label, View.OnClickListener action) {
        Button button = sessionButton(label, action);
        button.setMinimumWidth(0);
        button.setMinWidth(0);
        button.setMinimumHeight(0);
        button.setMinHeight(0);
        button.setPadding(dp(3), 0, dp(3), 0);
        button.setSingleLine(true);
        button.setTextSize(label.length() == 1 ? 20 : label.length() <= 3 ? 16 : 15);
        button.setTextColor(SessionPalette.KEY_LABEL);
        button.setBackground(SessionWidgets.shape(this, SessionPalette.KEYBOARD_TABS, 6));
        return button;
    }

    private void showCombinationToast() {
        showTransientMessage("组合键模式：选择" + ("windows".equals(hostPlatform) ? "Ctrl/Shift/Alt/Win" : "Control/Shift/Option/⌘")
                + "来使用组合键", SessionPalette.KEYBOARD_ACCENT, 2500);
    }

    private void buildTransientMessage() {
        transientMessage = SessionWidgets.text(this, "", 15, SessionPalette.LABEL, false);
        transientMessage.setGravity(Gravity.CENTER);
        transientMessage.setPadding(dp(14), dp(10), dp(14), dp(10));
        transientMessage.setBackground(SessionWidgets.shape(this, SessionPalette.TOAST, 10));
        transientMessage.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        FrameLayout.LayoutParams params = new FrameLayout.LayoutParams(-2, -2, Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL);
        params.bottomMargin = dp(12);
        stageLayout.addView(transientMessage, params);
        transientMessage.setVisibility(View.GONE);

        recordingBadge = SessionWidgets.text(this, "", 14, SessionPalette.LABEL, true);
        recordingBadge.setPadding(dp(12), dp(12), dp(12), dp(12));
        recordingBadge.setBackground(SessionWidgets.shape(this, SessionPalette.TOAST, 10));
        recordingBadge.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        recordingBadge.setOnClickListener(v -> sendCommandJson("{\"op\":\"stopRecording\"}"));
        FrameLayout.LayoutParams badgeParams = new FrameLayout.LayoutParams(-2, -2, Gravity.TOP | Gravity.END);
        badgeParams.setMargins(dp(8), dp(8), dp(8), 0);
        stageLayout.addView(recordingBadge, badgeParams);
        recordingBadge.setVisibility(View.GONE);
    }

    private void showTransientMessage(String text, int color, long duration) {
        uiHandler.removeCallbacks(hideTransientMessage);
        transientMessage.setMaxWidth(Math.max(dp(48), stageLayout.getWidth() - dp(48)));
        transientMessage.setText(text);
        transientMessage.setTextColor(color);
        transientMessage.setVisibility(View.VISIBLE);
        transientMessage.bringToFront();
        uiHandler.postDelayed(hideTransientMessage, duration);
    }

    private void toggleModifier(int index) {
        int state = switch (index) {
            case 0 -> stickyCtrl;
            case 1 -> stickyShift;
            case 2 -> stickyOpt;
            default -> stickyCmd;
        };
        if (!combinationMode) {
            clearAllStickyModifiers();
        }
        int next = combinationMode ? (state + 1) % 3 : (state == 0 ? 1 : 0);
        switch (index) {
            case 0 -> stickyCtrl = next;
            case 1 -> stickyShift = next;
            case 2 -> stickyOpt = next;
            default -> stickyCmd = next;
        }
        refreshModifierPills();
    }

    private void setToolsExpanded(boolean expanded) {
        hudExpanded = expanded;
        if (!expanded) {
            hideSoftKeyboard();
            closeOperations();
        }
        updateSessionChrome();
    }

    private void updateSessionChrome() {
        boolean expanded = hudExpanded || !connected;
        boolean control = canInjectControl();
        boolean keyboardOpen = expanded && control && keyboardPanelVisible;
        dockBox.setVisibility(connected && expanded && !keyboardOpen ? View.VISIBLE : View.GONE);
        restoreToolsBtn.setVisibility(connected && !expanded ? View.VISIBLE : View.GONE);
        keyboardPanel.setVisibility(keyboardOpen ? View.VISIBLE : View.GONE);
        computerKeyScroller.setVisibility(keyboardOpen && computerKeyboardSelected ? View.VISIBLE : View.GONE);
        styleKeyboardTab(inputMethodTab, !computerKeyboardSelected);
        styleKeyboardTab(computerKeyboardTab, computerKeyboardSelected);
        keyboardBtn.setEnabled(control);
        keyboardBtn.setAlpha(control ? 1 : 0.46f);
        keyboardBtn.setBackground(SessionWidgets.shape(this, keyboardOpen ? SessionPalette.TOOLBAR_ACTIVE : SessionPalette.BG, 6));
        operationsBtn.setBackground(SessionWidgets.shape(this, operationsVisible ? SessionPalette.TOOLBAR_ACTIVE : SessionPalette.BG, 6));
        overviewBtn.setVisibility(control && supportsDesktopActions ? View.VISIBLE : View.GONE);
        showDesktopBtn.setVisibility(control && supportsShowDesktop ? View.VISIBLE : View.GONE);
        updateMouseControls();
        syncGameKeys();
    }

    private void styleKeyboardTab(Button button, boolean selected) {
        button.setTextColor(selected ? SessionPalette.KEYBOARD_ACCENT : SessionPalette.KEY_LABEL);
        button.setBackground(SessionWidgets.shape(this, SessionPalette.KEYBOARD_TABS, 0));
        Drawable underline = selected ? SessionWidgets.shape(this, SessionPalette.KEYBOARD_ACCENT, 1) : null;
        if (underline != null) underline.setBounds(0, 0, (int) Math.ceil(button.getPaint().measureText(button.getText().toString())), dp(2));
        button.setCompoundDrawables(null, null, null, underline);
    }

    private void toggleViewOnly() {
        touchController.cancelInteractions();
        collaboration.cancelGesture();
        viewOnly = !viewOnly;
        if (viewOnly) {
            sendCommandJson("{\"op\":\"releaseInput\"}");
            clearAllStickyModifiers();
            hideSoftKeyboard();
        }
        touchController.updateCursorVisibility();
        updateSessionChrome();
        updatePanelStatus();
        refreshOperationsPage(true);
    }

    private LinearLayout dockButton(String label, int icon, View.OnClickListener onClick) {
        LinearLayout item = SessionWidgets.column(this);
        item.setGravity(Gravity.CENTER);
        item.setContentDescription(label);
        item.setOnClickListener(onClick);
        item.setBackground(SessionWidgets.shape(this, SessionPalette.BG, 6));
        item.addView(SessionWidgets.icon(this, icon, SessionPalette.TOOLBAR_ITEM),
                new LinearLayout.LayoutParams(dp(21), dp(21)));
        TextView text = SessionWidgets.text(this, label, 11, SessionPalette.TOOLBAR_ITEM, false);
        text.setGravity(Gravity.CENTER);
        text.setMaxLines(2);
        text.setEllipsize(TextUtils.TruncateAt.END);
        text.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(-1, -2);
        params.topMargin = dp(3);
        item.addView(text, params);
        return item;
    }

    private Button sessionButton(String label, View.OnClickListener onClick) {
        Button button = new Button(this);
        button.setText(label);
        button.setAllCaps(false);
        button.setLetterSpacing(0);
        button.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13);
        button.setMinimumWidth(dp(48));
        button.setMinWidth(dp(48));
        button.setMinimumHeight(dp(48));
        button.setMinHeight(dp(48));
        button.setStateListAnimator(null);
        button.setBackgroundTintList(null);
        button.setPadding(dp(10), dp(5), dp(10), dp(5));
        styleSessionButton(button, SessionPalette.LABEL, SessionPalette.CARD);
        button.setOnClickListener(onClick);
        return button;
    }

    private void styleSessionButton(Button button, int foreground, int surface) {
        button.setTextColor(foreground);
        button.setBackground(new RippleDrawable(ColorStateList.valueOf(0x339CB9FF),
                SessionWidgets.shape(this, surface, 10), null));
    }

    private void refreshModifierPills() {
        boolean windows = "windows".equals(hostPlatform);
        styleModButton(cmdModBtn, windows ? "Win" : "⌘", stickyCmd);
        styleModButton(ctrlModBtn, windows ? "Ctrl" : "Control", stickyCtrl);
        styleModButton(optModBtn, windows ? "Alt" : "Option", stickyOpt);
        styleModButton(shiftModBtn, "Shift", stickyShift);
    }

    private void styleModButton(Button button, String label, int state) {
        button.setText(state == 2 ? label + "•" : label);
        button.setTextColor(state != 0 ? SessionPalette.LABEL : SessionPalette.MODIFIER_LABEL);
        button.setBackground(SessionWidgets.shape(this, state != 0 ? SessionPalette.ACCENT : SessionPalette.KEYBOARD_TABS,
                6, combinationMode ? SessionPalette.KEYBOARD_ACCENT : 0));
    }

    private void buildCenterOverlay() {
        centerOverlay = new android.widget.ScrollView(this);
        centerOverlay.setBackground(SessionWidgets.shape(this, SessionPalette.PANEL, 14));
        centerOverlay.setClickable(true);
        LinearLayout content = new LinearLayout(this);
        content.setOrientation(LinearLayout.VERTICAL);
        content.setGravity(Gravity.CENTER_HORIZONTAL);
        int pad = dp(15);
        content.setPadding(pad, pad, pad, pad);

        overlayTitle = SessionWidgets.text(this, getString(R.string.connect_secure), 18, SessionPalette.LABEL, true);
        overlayTitle.setGravity(Gravity.CENTER);
        overlayTitle.setAccessibilityHeading(true);
        overlayTitle.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        content.addView(overlayTitle);

        overlayMessage = SessionWidgets.text(this, getString(R.string.wait_response), 14, SessionPalette.SECONDARY, false);
        overlayMessage.setGravity(Gravity.CENTER);
        overlayMessage.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        overlayMessage.setPadding(0, dp(8), 0, dp(12));
        content.addView(overlayMessage);

        LinearLayout actions = new LinearLayout(this);
        actions.setGravity(Gravity.CENTER);
        boolean narrow = getResources().getConfiguration().fontScale > 1.2f
                || getResources().getConfiguration().screenWidthDp < 340;
        if (narrow) actions.setOrientation(LinearLayout.VERTICAL);
        retryButton = sessionButton(getString(R.string.retry_now), v -> {
            if (retryAction != null) {
                retryAction.run();
            }
        });
        retryButton.setVisibility(View.GONE);
        styleSessionButton(retryButton, SessionPalette.LABEL, SessionPalette.ACCENT);
        LinearLayout.LayoutParams retryParams = new LinearLayout.LayoutParams(-2, -2);
        retryButton.setMinimumHeight(dp(48));
        if (narrow) retryParams.bottomMargin = dp(6);
        else retryParams.setMarginEnd(dp(6));
        actions.addView(retryButton, retryParams);

        returnButton = sessionButton(getString(R.string.cancel_connect), v -> finish());
        returnButton.setMinimumHeight(dp(48));
        actions.addView(returnButton, new LinearLayout.LayoutParams(-2, -2));
        content.addView(actions);

        centerOverlay.addView(content);
        FrameLayout.LayoutParams overlayParams = new FrameLayout.LayoutParams(-2, -2, Gravity.CENTER);
        overlayParams.setMargins(dp(20), dp(4), dp(20), dp(4));
        stageLayout.addView(centerOverlay, overlayParams);
    }

    private JSONObject viewerConfig() throws JSONException {
        JSONObject cfg = new JSONObject();
        cfg.put("host", record.address);
        cfg.put("port", record.port);
        cfg.put("allowUdp", !record.tcpOnly);
        JSONObject accountDevice = accountViewer ? AccountManager.get(this).state().optJSONObject("device") : null;
        cfg.put("deviceId", accountDevice != null ? accountDevice.optString("uuid") : store.viewerDeviceId());
        cfg.put("deviceName", accountDevice != null ? accountDevice.optString("name") : store.viewerDeviceName());

        if (!accountViewer && record.relayStrategy != null && !"direct".equals(record.relayStrategy)) {
            cfg.put("relayStrategy", record.relayStrategy);
            cfg.put("relayEndpoint", record.relayEndpoint);
            cfg.put("relayDeviceId", record.relayDeviceId);
            String required = effectiveAccountRelayID.isEmpty() ? record.accountRelayID : effectiveAccountRelayID;
            RelayNodeStore.Resolved relay = store.relays.resolve(record.relayEndpoint, required);
            if (relay == null && !required.isEmpty()) {
                throw new IllegalArgumentException(getString(R.string.account_relay_unavailable));
            }
            if (relay != null) {
                effectiveAccountRelayID = !required.isEmpty() ? required : relay.node == null ? "" : relay.node.accountRelayID;
                relay.addViewerCredentials(cfg);
            }
        }
        return cfg;
    }

    private void startApproval() {
        try {
            approvalHandle = NativeBridge.approvalStart(viewerConfig().toString());
            if (approvalHandle == 0) {
                diagnosticReport.end(true);
                showOverlay(getString(R.string.approval_unavailable), getString(R.string.approval_route_hint), null, null, getString(R.string.return_action));
                return;
            }
            approvalComparisonCode = null;
            comparisonConfirmed = false;
            pendingApprovedConnection = null;
            showOverlay(getString(R.string.approval_wait), getString(R.string.approval_sending), null, null, getString(R.string.cancel_connect));
            uiHandler.post(approvalPollTask);
        } catch (IllegalArgumentException e) {
            diagnosticReport.end(true);
            showOverlay(getString(R.string.relay_unavailable), e.getMessage(), null, null, getString(R.string.return_action));
        } catch (JSONException e) {
            diagnosticReport.end(true);
            showOverlay(getString(R.string.approval_unavailable), getString(R.string.connection_config_invalid), null, null, getString(R.string.return_action));
        }
    }

    private boolean pollApproval() {
        try {
            JSONObject status = new JSONObject(NativeBridge.approvalStatus(approvalHandle));
            switch (status.getString("state")) {
                case "waiting":
                    return true;
                case "comparison":
                    String code = status.getString("comparison");
                    if (!code.equals(approvalComparisonCode)) {
                        approvalComparisonCode = code;
                        showApprovalComparison();
                    }
                    return true;
                case "approved":
                    approvalComparisonCode = status.getString("comparison");
                    pendingApprovedConnection = new SecureCredentialStore.ApprovedConnection(
                            status.getString("id"), status.getString("code"));
                    stopApproval();
                    if (comparisonConfirmed) finishApprovedConnection();
                    else showApprovalComparison();
                    return false;
                default:
                    String reason = connectionReason(status, R.string.approval_incomplete);
                    stopApproval();
                    diagnosticReport.end(true);
                    showOverlay(getString(R.string.approval_missing), reason, getString(R.string.approval_retry), this::startApproval, getString(R.string.return_action));
                    return false;
            }
        } catch (JSONException e) {
            stopApproval();
            diagnosticReport.end(true);
            showOverlay(getString(R.string.approval_missing), getString(R.string.approval_status_failed), getString(R.string.approval_retry), this::startApproval, getString(R.string.return_action));
            return false;
        }
    }

    private void requestAccountPIN(String request, boolean invalid) {
        if (accountPINDialog != null) accountPINDialog.dismiss();
        EditText input = new EditText(this);
        input.setSingleLine(true);
        input.setInputType(InputType.TYPE_CLASS_NUMBER | InputType.TYPE_NUMBER_VARIATION_PASSWORD);
        input.setFilters(new android.text.InputFilter[]{new android.text.InputFilter.LengthFilter(6)});
        input.setSaveEnabled(false);
        input.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        input.setHint(R.string.unattended_pin_hint);

        AlertDialog dialog = new AlertDialog.Builder(this)
                .setTitle(R.string.unattended_pin_title)
                .setMessage(invalid ? getString(R.string.unattended_pin_invalid) : null)
                .setView(input)
                .setPositiveButton(R.string.connect, null)
                .setNegativeButton(R.string.cancel_connect, (d, which) -> finish())
                .setOnCancelListener(d -> finish())
                .create();
        accountPINDialog = dialog;
        dialog.setOnDismissListener(d -> {
            input.getText().clear();
            if (accountPINDialog == dialog) accountPINDialog = null;
        });
        dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        dialog.setOnShowListener(d -> dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
            String pin = input.getText().toString();
            if (!pin.matches("[0-9]{6}")) {
                input.setError(getString(R.string.unattended_pin_hint));
                return;
            }
            try {
                sendCommandJson(new JSONObject().put("op", "accountPin").put("request", request).put("pin", pin).toString());
            } catch (JSONException ignored) { }
            dialog.dismiss();
        }));
        dialog.show();
    }

    private String connectionReason(JSONObject event, int fallback) {
        return switch (event.optString("reasonCode")) {
            case "denied" -> getString(R.string.connection_denied);
            case "bad_secret" -> getString(R.string.bad_secret);
            default -> switch (event.optString("reason")) {
                case "被控端已结束本次连接" -> getString(R.string.host_ended);
                case "远端已停止观看许可" -> getString(R.string.view_revoked);
                case "" -> getString(fallback);
                default -> event.optString("reason");
            };
        };
    }

    private void showApprovalComparison() {
        showOverlay(comparisonConfirmed ? getString(R.string.approval_wait) : getString(R.string.approval_confirm),
                getString(R.string.comparison_help, approvalComparisonCode),
                comparisonConfirmed ? null : getString(R.string.approval_code_match),
                comparisonConfirmed ? null : this::confirmApprovalComparison, getString(R.string.cancel_connect));
    }

    private void confirmApprovalComparison() {
        if (isFinishing() || approvalComparisonCode == null) return;
        comparisonConfirmed = true;
        if (pendingApprovedConnection != null) finishApprovedConnection();
        else showApprovalComparison();
    }

    private void finishApprovedConnection() {
        SecureCredentialStore.ApprovedConnection approved = pendingApprovedConnection;
        pendingApprovedConnection = null;
        approvalComparisonCode = null;
        try {
            store.secrets.saveApprovedConnection(record.id, approved);
        } catch (Exception e) {
            showOverlay(getString(R.string.approval_save_failed), getString(R.string.approval_storage_hint), getString(R.string.approval_retry), this::startApproval, getString(R.string.return_action));
            return;
        }
        showOverlay(getString(R.string.connect_secure), getString(R.string.approval_saved), null, null, getString(R.string.cancel_connect));
        startNativeSession(approved.code, approved.id);
    }

    private void stopApproval() {
        if (approvalHandle == 0) return;
        NativeBridge.approvalStop(approvalHandle);
        approvalHandle = 0;
    }

    private void startDecoderIfReady(SurfaceHolder holder) {
        if (sessionHandle == 0 || decoder != null || !holder.getSurface().isValid()) return;
        decoder = new VideoSurfaceDecoder(
                getSystemService(android.os.PowerManager.class),
                sessionHandle,
                holder.getSurface(),
                videoWidth,
                videoHeight,
                () -> runOnUiThread(() -> {
                    if (connected) {
                        pictureReady = true;
                        if (decoder != null) diagnosticReport.frame(videoWidth, videoHeight, decoder.currentCodec());
                        centerOverlay.setVisibility(View.GONE);
                    }
                }));
        decoder.setPresentationListener((owner, frame) -> {
            if (decoder == owner) collaboration.presented(frame);
        });
        decoder.start();
    }

    private void startNativeSession(String pairingCode, String approvedID) {
        if (decoderProbe != null) decoderProbe.interrupt();
        pendingNativeStart = null;
        Context context = getApplicationContext();
        decoderProbe = new Thread(() -> {
            Thread probe = Thread.currentThread();
            var decoders = ViewerVideoCapabilities.detectDecoders(context);
            runOnUiThread(() -> {
                if (decoderProbe != probe || isFinishing() || isDestroyed()) return;
                decoderProbe = null;
                pendingNativeStart = () -> openNativeSession(pairingCode, approvedID, decoders);
                startWhenVisible();
            });
        }, "quietdesk-video-capabilities");
        decoderProbe.start();
    }

    private void startWhenVisible() {
        if (!started || pendingNativeStart == null || isFinishing()) return;
        Runnable open = pendingNativeStart;
        pendingNativeStart = null;
        open.run();
    }

    private void openNativeSession(String pairingCode, String approvedID, org.json.JSONArray decoders) {
        try {
            appliedLongestEdge = record.longestEdge;
            appliedFps = record.framesPerSecond;
            appliedMbps = record.megabits;

            File clipStorage = new File(getFilesDir(), "session_clipboard");
            if (!clipStorage.exists()) {
                clipStorage.mkdirs();
            }

            JSONObject cfg = viewerConfig();
            cfg.put("code", pairingCode);
            cfg.put("approvedId", approvedID);
            if (teamOrganization != null) {
                if (!teamScopeCurrent()) {
                    showOverlay(getString(R.string.session_start_failed), getString(R.string.team_login_expired), null, null, getString(R.string.return_action));
                    return;
                }
                cfg.put("teamDevice", new JSONObject().put("organizationId", teamOrganization)
                        .put("machineId", teamMachine).put("directoryEpoch", teamEpoch));
            } else if (accountViewer) {
                cfg.put("accountSecret", accountSecret);
                accountSecret = null;
                JSONObject owner = AccountManager.get(this).state().optJSONObject("account");
                if (owner != null && !record.id.isEmpty()) {
                    cfg.put("accountApproved", store.secrets.loadIDApproval(record.id, AccountAddress.deviceId(record.address), owner.optString("id")));
                }
            }
            cfg.put("longestEdge", record.longestEdge);
            cfg.put("framesPerSecond", record.framesPerSecond);
            cfg.put("megabits", record.megabits);
            cfg.put("autoReconnect", teamOrganization == null);
            JSONObject videoCapabilities = new JSONObject().put("decoders", decoders);
            android.view.Display display = surfaceView.getDisplay();
            if (display != null) videoCapabilities.put("displayRefreshHz", Math.round(display.getRefreshRate()));
            cfg.put("videoCapabilities", videoCapabilities);
            cfg.put("storageDir", clipStorage.getAbsolutePath());
            cfg.put("collaboration", true);
            cfg.put("collaborationMic", getPackageManager().hasSystemFeature(android.content.pm.PackageManager.FEATURE_MICROPHONE));

            sessionHandle = NativeBridge.viewerStart(cfg.toString());
            if (sessionHandle == 0) {
                diagnosticReport.end(true);
                showOverlay(getString(R.string.session_start_failed), accountViewer ? getString(R.string.account_connect_failed) : getString(R.string.connect_config_hint), null, null, getString(R.string.return_action));
                return;
            }
            startDecoderIfReady(surfaceView.getHolder());
            registerNetworkHandoffMonitor();
            polling = true;
            uiHandler.post(pollTask);
        } catch (Exception e) {
            diagnosticReport.end(true);
            showOverlay(getString(R.string.start_error), e.getMessage(), null, null, getString(R.string.return_action));
        }
    }

    // MARK: - Hardware Key Events & IME Routing

    @Override
    public boolean dispatchKeyEvent(KeyEvent event) {
        int keyCode = event.getKeyCode();
        if (talkButton != null && talkButton.hasFocus() && (keyCode == KeyEvent.KEYCODE_ENTER
                || keyCode == KeyEvent.KEYCODE_SPACE || keyCode == KeyEvent.KEYCODE_DPAD_CENTER)) {
            if (event.getAction() == KeyEvent.ACTION_DOWN && event.getRepeatCount() == 0) beginTalk();
            if (event.getAction() == KeyEvent.ACTION_UP) sessionAudio.stopTalking();
            return true;
        }
        if (keyCode == KeyEvent.KEYCODE_VOLUME_UP
                || keyCode == KeyEvent.KEYCODE_VOLUME_DOWN
                || keyCode == KeyEvent.KEYCODE_VOLUME_MUTE) {
            return super.dispatchKeyEvent(event);
        }
        if (keyCode == KeyEvent.KEYCODE_ESCAPE && event.getAction() == KeyEvent.ACTION_DOWN) {
            touchController.releasePointerCaptureIfHeld();
        }
        if (canForwardIme()) return super.dispatchKeyEvent(event);
        if (canUseGameKeys() && event.getDeviceId() > 0) return true;
        if (canInjectControl() && event.getDeviceId() > 0) {
            boolean down = event.getAction() == KeyEvent.ACTION_DOWN;
            if (down || event.getAction() == KeyEvent.ACTION_UP) {
                try {
                    JSONObject cmd = new JSONObject();
                    cmd.put("op", "androidKey");
                    cmd.put("keyCode", keyCode);
                    cmd.put("down", down);
                    cmd.put("repeat", event.getRepeatCount() > 0);
                    cmd.put("metaState", event.getMetaState());
                    cmd.put("stickyFlags", activeModifierFlags());
                    if (NativeBridge.viewerCommand(sessionHandle, cmd.toString()) == 0) {
                        if (!down) {
                            consumeOneShotModifiers();
                        }
                        return true;
                    }
                } catch (Exception ignored) {
                }
            }
        }
        return super.dispatchKeyEvent(event);
    }

    private void handleCommittedImeText(String text, boolean submitReturn) {
        handleCommittedImeText(text, submitReturn, false);
    }

    private void handleCommittedImeText(String text, boolean submitReturn, boolean composed) {
        if (!canInjectControl() || text == null || text.isEmpty()) {
            return;
        }
        boolean hasNonShiftSticky = stickyCmd != 0 || stickyCtrl != 0 || stickyOpt != 0;
        boolean singleAscii = text.length() == 1 && text.charAt(0) < 128;

        try {
            if (supportsTypeText && (composed || !singleAscii || (!hasNonShiftSticky && submitReturn))) {
                JSONObject cmd = new JSONObject();
                cmd.put("op", "typeText");
                cmd.put("text", text);
                cmd.put("submitReturn", submitReturn);
                NativeBridge.viewerCommand(sessionHandle, cmd.toString());
                consumeOneShotModifiers();
                return;
            }
            JSONObject cmd = new JSONObject();
            cmd.put("op", "asciiText");
            cmd.put("text", text);
            cmd.put("stickyFlags", composed ? 0L : activeModifierFlags());
            NativeBridge.viewerCommand(sessionHandle, cmd.toString());
            if (submitReturn) {
                sendMacKeyTap(0x24, 0L);
            }
            consumeOneShotModifiers();
        } catch (Exception ignored) {
        }
    }

    private void sendMacKeyTap(int macKeyCode, long flags) {
        if (!canInjectControl()) {
            return;
        }
        sendMacKey(macKeyCode, true, flags);
        sendMacKey(macKeyCode, false, flags);
        consumeOneShotModifiers();
    }

    private void sendMacKey(int code, boolean down, long flags) {
        try {
            JSONObject key = new JSONObject();
            key.put("op", "macKey");
            key.put("keyCode", code);
            key.put("down", down);
            key.put("repeat", false);
            key.put("flags", flags);
            NativeBridge.viewerCommand(sessionHandle, key.toString());
        } catch (Exception ignored) {
        }
    }

    private void sendDesktopKeyboardKey(int code) {
        if (!canInjectControl()) {
            return;
        }
        long flags = activeModifierFlags();
        if (!"windows".equals(hostPlatform) || flags == 0) {
            sendMacKeyTap(code, flags);
            return;
        }

        // Windows maintains a modifier state across events. Explicit key edges keep one-shot
        // combinations from affecting later input. The right Command wire key maps to Win.
        for (int i = 0; i < WINDOWS_VIRTUAL_MODIFIERS.length; i++) {
            long modifier = WINDOWS_VIRTUAL_MODIFIERS[i];
            if ((flags & modifier) != 0) {
                sendMacKey(WINDOWS_VIRTUAL_MODIFIER_KEYS[i], true, flags);
            }
        }
        sendMacKeyTap(code, flags);
        for (int i = WINDOWS_VIRTUAL_MODIFIERS.length - 1; i >= 0; i--) {
            long modifier = WINDOWS_VIRTUAL_MODIFIERS[i];
            if ((flags & modifier) != 0) {
                flags &= ~modifier;
                sendMacKey(WINDOWS_VIRTUAL_MODIFIER_KEYS[i], false, flags);
            }
        }
    }

    private void toggleKeyboardPanel() {
        if (keyboardPanelVisible) {
            hideSoftKeyboard();
            updateSessionChrome();
        } else {
            switchKeyboard(false);
        }
    }

    private void switchKeyboard(boolean computer) {
        if (!canInjectControl()) {
            return;
        }
        closeOperations();
        keyboardPanelVisible = true;
        computerKeyboardSelected = computer;
        updateSessionChrome();
        if (computer) {
            dismissInputMethod();
        } else {
            hiddenImeInput.post(() -> {
                if (!keyboardPanelVisible || computerKeyboardSelected || !canInjectControl()) {
                    return;
                }
                InputMethodManager imm = (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
                if (imm != null && hiddenImeInput.requestFocus()) {
                    sendCommandJson("{\"op\":\"releaseInput\"}");
                    discardImeText();
                    keyboardRequested = imm.showSoftInput(hiddenImeInput, InputMethodManager.SHOW_IMPLICIT);
                }
            });
        }
    }

    private void dismissInputMethod() {
        discardImeText();
        if (keyboardRequested || keyboardVisible || hiddenImeInput.hasFocus()) {
            InputMethodManager imm = (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
            if (imm != null) {
                imm.hideSoftInputFromWindow(hiddenImeInput.getWindowToken(), 0);
            }
            stageLayout.requestFocus();
        }
        keyboardRequested = false;
    }

    private void hideSoftKeyboard() {
        keyboardPanelVisible = false;
        dismissInputMethod();
    }

    @Override
    public void onBackPressed() {
        if (keyboardPanelVisible) {
            hideSoftKeyboard();
            updateSessionChrome();
        } else if (operationsVisible && operationsPage != OperationsPage.ROOT) {
            backOperationsPage();
        } else if (operationsVisible) {
            closeOperations();
        } else {
            super.onBackPressed();
        }
    }

    private void showSecurePasswordDialog() {
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        int pad = dp(18);
        box.setPadding(pad, dp(12), pad, dp(4));

        final EditText pwdInput = new EditText(this);
        pwdInput.setHint("输入模拟键入内容（不写入剪贴板）");
        pwdInput.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
        pwdInput.setSingleLine(true);
        box.addView(pwdInput);

        final CheckBox enterBox = new CheckBox(this);
        enterBox.setText("键入完成后自动按下回车（Return）");
        enterBox.setChecked(true);
        box.addView(enterBox);

        new AlertDialog.Builder(this)
                .setTitle("安全模拟键入")
                .setView(box)
                .setPositiveButton("立即键入", (d, w) -> {
                    String secret = pwdInput.getText().toString();
                    pwdInput.setText("");
                    if (!secret.isEmpty()) {
                        handleCommittedImeText(secret, enterBox.isChecked());
                    }
                })
                .setNegativeButton(getString(R.string.cancel), null)
                .show();
    }

    // MARK: - TouchInputController.Callback

    @Override
    public long sessionHandle() {
        return sessionHandle;
    }

    @Override
    public boolean canInjectControl() {
        return connected && hostCanControl && allows("input") && !viewOnly;
    }

    private boolean allows(String permission) {
        return sessionPermissions == null || sessionPermissions.optBoolean(permission);
    }

    @Override
    public long activeModifierFlags() {
        long flags = 0L;
        if (stickyCmd != 0) flags |= "windows".equals(hostPlatform) ? FLAG_WINDOWS : FLAG_COMMAND;
        if (stickyCtrl != 0) flags |= FLAG_CONTROL;
        if (stickyOpt != 0) flags |= FLAG_OPTION;
        if (stickyShift != 0) flags |= FLAG_SHIFT;
        return flags;
    }

    @Override
    public void consumeOneShotModifiers() {
        boolean changed = false;
        if (stickyCmd == 1) { stickyCmd = 0; changed = true; }
        if (stickyCtrl == 1) { stickyCtrl = 0; changed = true; }
        if (stickyOpt == 1) { stickyOpt = 0; changed = true; }
        if (stickyShift == 1) { stickyShift = 0; changed = true; }
        if (changed) {
            runOnUiThread(this::refreshModifierPills);
        }
    }

    private void clearAllStickyModifiers() {
        stickyCmd = 0;
        stickyCtrl = 0;
        stickyOpt = 0;
        stickyShift = 0;
        refreshModifierPills();
    }

    @Override
    public int remoteWidth() {
        return videoWidth;
    }

    @Override
    public int remoteHeight() {
        return videoHeight;
    }

    @Override
    public boolean supportsRelativeMouse() {
        return supportsRelativeMouse;
    }

    @Override
    public void onZoomChanged(float scale) {
        refreshOperationsPage(true);
    }

    @Override
    public void onDragChanged(boolean dragging) {
        draggingLabel.setVisibility(dragging ? View.VISIBLE : View.GONE);
    }

    // MARK: - Lifecycle & Event Polling

    @Override
    protected void onStart() {
        super.onStart();
        started = true;
        refreshVoicePermissions();
        startWhenVisible();
        if (sessionHandle != 0) {
            sendCommandJson("{\"op\":\"idle\",\"idle\":false}");
            sendCommandJson("{\"op\":\"pause\",\"paused\":false}");
        }
    }

    @Override
    protected void onSaveInstanceState(Bundle state) {
        super.onSaveInstanceState(state);
        state.putStringArrayList("receivedFiles", receivedFiles);
        state.putStringArrayList("exportingFiles", exportingFiles);
    }

    @Override
    public void onWindowFocusChanged(boolean focused) {
        super.onWindowFocusChanged(focused);
        screenshot.foreground(focused && screenshotResumed);
        if (!focused) {
            discardImeText();
            sendCommandJson("{\"op\":\"releaseInput\"}");
            if (virtualMouse != null) clearAllStickyModifiers();
        }
        syncGameKeys();
        if (!focused && collaboration != null) {
            clearGameKeys();
            collaboration.cancelGesture();
            sessionAudio.stopTalking();
            touchController.cancelInteractions();
            touchController.releasePointerCaptureIfHeld();
        }
    }

    @Override
    protected void onResume() {
        super.onResume();
        screenshotResumed = true;
        screenshot.foreground(hasWindowFocus());
    }

    @Override
    protected void onUserLeaveHint() {
        screenshot.invalidate();
        super.onUserLeaveHint();
    }

    @Override
    protected void onPause() {
        screenshotResumed = false;
        screenshot.foreground(false);
        discardImeText();
        clearGameKeys();
        collaboration.cancelGesture();
        sessionAudio.suspend();
        remoteAudioEnabled = false;
        super.onPause();
    }

    @Override
    protected void onStop() {
        collaboration.cancelGesture();
        started = false;
        refreshVoicePermissions();
        if (sessionHandle != 0) sendCommandJson("{\"op\":\"stopRecording\"}");
        chat.close();
        closeSystemSummary();
        if (touchController != null) {
            touchController.cancelInteractions();
            touchController.releasePointerCaptureIfHeld();
            clearAllStickyModifiers();
        }
        if (sessionHandle != 0 && !isFinishing()) {
            sendCommandJson("{\"op\":\"releaseInput\"}");
            sendCommandJson("{\"op\":\"pause\",\"paused\":true}");
            sendCommandJson("{\"op\":\"idle\",\"idle\":true}");
        }
        super.onStop();
    }

    @Override
    protected void onDestroy() {
        if (accountPINDialog != null) accountPINDialog.dismiss();
        screenshot.invalidate();
        if (surfaceView != null) unregisterReceiver(screenshotScreenOff);
        if (decoderProbe != null) decoderProbe.interrupt();
        decoderProbe = null;
        pendingNativeStart = null;
        if (relaySessionAccount != null) relaySessionAccount.removeListener(relayMembership);
        polling = false;
        uiHandler.removeCallbacksAndMessages(null);
        stopApproval();
        unregisterNetworkHandoffMonitor();
        if (sessionAudio != null) sessionAudio.suspend();
        stopDecoder();
        if (sessionHandle != 0) {
            NativeBridge.viewerStop(sessionHandle);
            sessionHandle = 0;
        }
        if (diagnosticReport != null) {
            activeSessionCount--;
            lastSessionEndedElapsedMs = android.os.SystemClock.elapsedRealtime();
            diagnosticReport.end(false);
        }
        super.onDestroy();
    }

    private void registerNetworkHandoffMonitor() {
        ConnectivityManager cm = (ConnectivityManager) getSystemService(Context.CONNECTIVITY_SERVICE);
        if (cm == null || networkCallback != null) {
            return;
        }
        networkCallback = new ConnectivityManager.NetworkCallback() {
            @Override
            public void onAvailable(Network network) {
                String nextKey = network.toString();
                if (!activeNetworkKey.isEmpty() && !activeNetworkKey.equals(nextKey) && sessionHandle != 0) {
                    uiHandler.post(() -> sendCommandJson("{\"op\":\"networkChanged\"}"));
                }
                activeNetworkKey = nextKey;
            }
        };
        try {
            cm.registerDefaultNetworkCallback(networkCallback);
        } catch (Exception ignored) {
            networkCallback = null;
        }
    }

    private void unregisterNetworkHandoffMonitor() {
        ConnectivityManager cm = (ConnectivityManager) getSystemService(Context.CONNECTIVITY_SERVICE);
        if (cm != null && networkCallback != null) {
            try {
                cm.unregisterNetworkCallback(networkCallback);
            } catch (Exception ignored) {
            }
            networkCallback = null;
        }
    }

    private void pollEventsOnce() {
        String raw = NativeBridge.viewerPollEvents(sessionHandle, 32);
        if (raw == null || raw.length() <= 2) {
            return;
        }
        try {
            JSONArray events = new JSONArray(raw);
            for (int i = 0; i < events.length(); i++) {
                JSONObject ev = events.optJSONObject(i);
                if (ev == null) {
                    continue;
                }
                String kind = ev.optString("event", "");
                switch (kind) {
                    case "sessionCapabilities": {
                        supportsSystemSummary = ev.optBoolean("systemSummary");
                        supportsChat = ev.optBoolean("chat");
                        supportsRecording = ev.optBoolean("recording");
                        break;
                    }
                    case "chatPeer", "chatLocal", "chatText": {
                        chat.receive(ev);
                        break;
                    }
                    case "recording": {
                        showRecordingState(ev);
                        break;
                    }
                    case "systemSummary": {
                        showSystemSummary(ev);
                        break;
                    }
                    case "collaborationCapabilities":
                        collaborationCapabilities = ev;
                        collaboration.capabilities(ev);
                        refreshVoicePermissions();
                        refreshOperationsPage(true);
                        break;
                    case "collaborationVoice":
                        sessionAudio.voiceEpoch(ev.optLong("epoch"));
                        break;
                    case "collaborationCanvas": collaboration.declare(ev.optJSONObject("state")); break;
                    case "collaborationDraw": collaboration.drawPeer(ev.optJSONArray("points")); break;
                    case "collaborationClear": collaboration.clearPeer(); break;
                    case "sessionPermissions": {
                        sessionPermissions = ev.isNull("sessionID") ? null : ev;
                        collaboration.permissions(sessionPermissions);
                        sessionAudio.stopTalking();
                        refreshVoicePermissions();
                        chat.permission(sessionPermissions != null && allows("chat"));
                        if (sessionPermissions == null || !allows("systemSummary")) closeSystemSummary();
                        if (!canInjectControl()) {
                            touchController.cancelInteractions();
                            clearAllStickyModifiers();
                            hideSoftKeyboard();
                        }
                        updateSessionChrome();
                        refreshOperationsPage(true);
                        break;
                    }
                    case "connected": {
                        collaborationCapabilities = null;
                        sessionPermissions = null;
                        refreshVoicePermissions();
                        supportsSystemSummary = false;
                        supportsChat = false;
                        supportsRecording = false;
                        chat.reset();
                        closeSystemSummary();
                        connected = true;
                        hostCanControl = ev.optBoolean("canControl", false);
                        supportsLiveSettings = ev.optBoolean("liveSettings", false);
                        supportsRelativeMouse = ev.optBoolean("relativeMouse", false);
                        supportsTypeText = ev.optBoolean("typeText", false);
                        supportsInputActions = ev.optBoolean("inputActions", false);
                        supportsRemoteAudio = ev.optBoolean("remoteAudio", false);
                        diagnosticReport.connected(hostCanControl, supportsLiveSettings, supportsRemoteAudio);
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
                        refreshModifierPills();
                        appliedLongestEdge = ev.optLong("longestEdge", appliedLongestEdge);
                        appliedFps = ev.optLong("framesPerSecond", appliedFps);
                        appliedMbps = ev.optLong("megabits", appliedMbps);
                        String remoteName = ev.optString("name", "");
                        String remoteId = ev.isNull("deviceId") ? "" : ev.optString("deviceId", "");
                        videoWidth = Math.max(2, ev.optInt("width", videoWidth));
                        videoHeight = Math.max(2, ev.optInt("height", videoHeight));
                        cursorView.setRemoteDimensions(videoWidth, videoHeight);
                        touchController.updateCursorVisibility();
                        if (decoder != null) {
                            decoder.updateDimensions(videoWidth, videoHeight);
                        }
                        if (!remoteName.isEmpty()) {
                            hostName = remoteName;
                        }
                        updateSessionChrome();
                        if (!accountViewer) store.updateConfirmedHost(record.id, remoteName, remoteId);
                        int rememberedEffects = effectsMemory == null ? 0 : effectsMemory.connectionState();
                        if (supportsSessionEffects && rememberedEffects != 0) {
                            boolean muted = (rememberedEffects & SessionEffectsMemory.MUTED) != 0;
                            boolean privacy = (rememberedEffects & SessionEffectsMemory.PRIVACY) != 0;
                            boolean lock = (rememberedEffects & SessionEffectsMemory.LOCK) != 0 && supportsSessionLock;
                            boolean dim = (rememberedEffects & SessionEffectsMemory.DIM) != 0 && supportsDisplayDimming && builtInDisplayDimmable;
                            if (muted || privacy || lock || dim) {
                                postEffects(muted, privacy, lock, dim);
                            }
                        }
                        applyAspectFitLayout();
                        updatePanelStatus();
                        refreshOperationsPage(true);
                        centerOverlay.setVisibility(View.GONE);
                        if (deviceMemoryKey != null && getSharedPreferences("quietdesk_session_effects", Context.MODE_PRIVATE)
                                .getBoolean("lock_unconfirmed_" + deviceMemoryKey, false)) {
                            setLockUnconfirmed(false);
                            showTransientMessage(remoteScreenLocked ? "上次断开后的自动锁屏已生效：被控端处于锁屏状态。"
                                    : "上次断开后被控端当前未处于锁屏状态，自动锁屏可能没有生效。", SessionPalette.LABEL, 6000);
                        }
                        offerSavedUnlock();
                        break;
                    }
                    case "control": {
                        if (!ev.optBoolean("canControl")) collaboration.cancelGesture();
                        if (hostCanControl && !ev.optBoolean("canControl", false)) {
                            touchController.cancelInteractions();
                        }
                        hostCanControl = ev.optBoolean("canControl", false);
                        touchController.updateCursorVisibility();
                        if (!canInjectControl()) {
                            clearAllStickyModifiers();
                            hideSoftKeyboard();
                        }
                        updateSessionChrome();
                        updatePanelStatus();
                        refreshOperationsPage(true);
                        break;
                    }
                    case "cursor": {
                        long seq = ev.optLong("imageSeq", 0L);
                        if (seq != lastCursorImageSeq) {
                            lastCursorImageSeq = seq;
                            byte[] png = ev.optBoolean("hasImage", false)
                                    ? NativeBridge.viewerGetCursorPng(sessionHandle)
                                    : null;
                            cursorView.updateShape(
                                    png,
                                    ev.optDouble("logicalWidth", 16.0),
                                    ev.optDouble("logicalHeight", 24.0),
                                    ev.optDouble("hotSpotX", 0.0),
                                    ev.optDouble("hotSpotY", 0.0));
                        }
                        if (ev.optBoolean("inDisplay", false)) {
                            touchController.updateHostPosition(ev.optDouble("x", 0.5), ev.optDouble("y", 0.5));
                        }
                        break;
                    }
                    case "typeTextResult": {
                        String err = ev.isNull("error") ? null : ev.optString("error", null);
                        if (err != null && !err.isEmpty()) {
                            Toast.makeText(this, "模拟键入提示：" + err, Toast.LENGTH_SHORT).show();
                        }
                        break;
                    }
                    case "stream": {
                        videoWidth = Math.max(2, ev.optInt("width", videoWidth));
                        videoHeight = Math.max(2, ev.optInt("height", videoHeight));
                        appliedLongestEdge = ev.optLong("longestEdge", appliedLongestEdge);
                        appliedFps = ev.optLong("framesPerSecond", appliedFps);
                        appliedMbps = ev.optLong("megabits", appliedMbps);
                        cursorView.setRemoteDimensions(videoWidth, videoHeight);
                        if (decoder != null) {
                            decoder.updateDimensions(videoWidth, videoHeight);
                        }
                        String err = ev.isNull("error") ? null : ev.optString("error", null);
                        if (err != null && !err.isEmpty()) {
                            Toast.makeText(this, "画质调整提示：" + err, Toast.LENGTH_SHORT).show();
                        }
                        applyAspectFitLayout();
                        updatePanelStatus();
                        refreshOperationsPage(true);
                        break;
                    }
                    case "displays": {
                        collaboration.pendingDisplay(!ev.isNull("pending"));
                        remoteDisplays.clear();
                        JSONArray arr = ev.optJSONArray("displays");
                        if (arr != null) {
                            for (int d = 0; d < arr.length(); d++) {
                                JSONObject obj = arr.optJSONObject(d);
                                if (obj != null) {
                                    remoteDisplays.add(new DisplayItem(
                                            obj.optLong("id", 0L),
                                            obj.optString("name", "显示器"),
                                            obj.optInt("width", 0),
                                            obj.optInt("height", 0),
                                            obj.optBoolean("isMain", false)));
                                }
                            }
                        }
                        if (!ev.isNull("selected")) {
                            selectedDisplayId = ev.optLong("selected", selectedDisplayId);
                        }
                        String err = ev.isNull("error") ? null : ev.optString("error", null);
                        if (err != null && !err.isEmpty()) {
                            Toast.makeText(this, "显示器切换失败：" + err, Toast.LENGTH_SHORT).show();
                        }
                        refreshOperationsPage(true);
                        break;
                    }
                    case "audio": {
                        boolean enabled = ev.optBoolean("enabled");
                        sessionAudio.systemReply(enabled, ev.optBoolean("pending"));
                        remoteAudioEnabled = enabled && sessionAudio.wantsSystem();
                        String err = ev.isNull("error") ? null : ev.optString("error", null);
                        if (err != null && !err.isEmpty()) {
                            Toast.makeText(this, "音频提示：" + err, Toast.LENGTH_SHORT).show();
                        }
                        updatePanelStatus();
                        refreshOperationsPage(true);
                        break;
                    }
                    case "sessionEffects": {
                        effectMuted = ev.optBoolean("muted", false);
                        effectPrivacy = ev.optBoolean("privacy", false);
                        effectLockOnDisconnect = ev.optBoolean("lockOnDisconnect", false);
                        effectDimBuiltIn = ev.optBoolean("dimBuiltInDisplay", false);
                        setLockUnconfirmed(effectLockOnDisconnect);
                        if (effectsMemory != null) {
                            effectsMemory.confirmed(SessionEffectsMemory.flags(effectMuted, effectPrivacy, effectLockOnDisconnect, effectDimBuiltIn));
                        }
                        String err = ev.isNull("error") ? null : ev.optString("error", null);
                        if (err != null && !err.isEmpty()) {
                            Toast.makeText(this, "主机模式提示：" + err, Toast.LENGTH_SHORT).show();
                        }
                        refreshOperationsPage(true);
                        break;
                    }
                    case "sessionUnlock": {
                        String outcome = ev.optString("outcome", "");
                        String err = ev.isNull("error") ? null : ev.optString("error", null);
                        if ("unlocked".equals(outcome) || "notLocked".equals(outcome)) {
                            remoteScreenLocked = false;
                            Toast.makeText(this, "远端屏幕已解锁", Toast.LENGTH_SHORT).show();
                        } else if (savedUnlockPending) {
                            Toast.makeText(this, "保存的锁屏密码未能解锁，请在“安全”中重新设置自动解锁", Toast.LENGTH_LONG).show();
                        } else if (err != null && !err.isEmpty()) {
                            Toast.makeText(this, "解锁未完成：" + err, Toast.LENGTH_SHORT).show();
                        }
                        savedUnlockPending = false;
                        refreshOperationsPage(true);
                        break;
                    }
                    case "desktopAction": {
                        String err = ev.isNull("error") ? null : ev.optString("error", null);
                        if (exitLockTimeout != null) {
                            if (err == null || err.isEmpty()) finishWithLockReport("已断开，被控端已锁屏。", true);
                            else finishWithLockReport("已断开，但锁屏指令未成功：" + err + "。被控端仍会在断开后自行锁屏，下次连接时会显示它是否处于锁屏。", false);
                            break;
                        }
                        String outcome = ev.optString("powerOutcome", "");
                        String message = switch (outcome) {
                            case "submitted" -> "远端系统已接受操作请求";
                            case "denied" -> "电源操作被拒绝";
                            case "failed" -> "电源操作提交失败";
                            case "unconfirmed" -> "电源操作结果未确认";
                            default -> err == null ? null : "操作失败";
                        };
                        if (message != null) {
                            showTransientMessage(err == null ? message : err, SessionPalette.LABEL, 5000);
                        }
                        break;
                    }
                    case "clipboardManifest": {
                        remoteClipboardKind = ev.optString("kind", "");
                        break;
                    }
                    case "clipboardText": {
                        String text = ev.optString("text", "");
                        ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
                        if (cm != null && !text.isEmpty()) {
                            cm.setPrimaryClip(ClipData.newPlainText("QuietDesk", text));
                            Toast.makeText(this, "已拉取远端文本到本机剪贴板（" + text.length() + " 字）", Toast.LENGTH_SHORT).show();
                        }
                        break;
                    }
                    case "clipboardPng": {
                        byte[] png = NativeBridge.viewerPopReceivedPng(sessionHandle);
                        if (png != null && png.length > 0) {
                            File outDir = receivedDownloadsDir();
                            File outFile = new File(outDir, "clipboard-" + System.currentTimeMillis() + ".png");
                            try (FileOutputStream fos = new FileOutputStream(outFile)) {
                                fos.write(png);
                                Toast.makeText(this, "已接收剪贴板图片：" + outFile.getName(), Toast.LENGTH_SHORT).show();
                            } catch (Exception ignored) {
                            }
                        }
                        break;
                    }
                    case "fileOffer": {
                        showIncomingFileOfferDialog(ev);
                        break;
                    }
                    case "filesReceived": {
                        boolean ok = ev.optBoolean("success", false);
                        JSONArray paths = ev.optJSONArray("paths");
                        if (paths != null && paths.length() > 0) {
                            for (int path = 0; path < paths.length(); path++) {
                                addExportPath(paths.getString(path));
                            }
                            refreshOperationsPage(true);
                        }
                        Toast.makeText(this, ok ? "文件已接收，可在「更多」中选择保存位置" : "部分文件接收失败",
                                Toast.LENGTH_LONG).show();
                        break;
                    }
                    case "mediaCommitted": {
                        mediaCommitted = true;
                        updatePanelStatus();
                        break;
                    }
                    case "accountPIN":
                        requestAccountPIN(ev.getString("request"), ev.getBoolean("invalid"));
                        break;
                    case "accountRoute": {
                        relayPathStatus = ev.optString("label");
                        DiagnosticReport.Route controlRoute = switch (ev.optString("controlRoute")) {
                            case "direct" -> DiagnosticReport.Route.direct;
                            case "relay" -> DiagnosticReport.Route.relay;
                            case "tailnet" -> DiagnosticReport.Route.tailnet;
                            default -> null;
                        };
                        String selection = ev.isNull("selection") ? null : ev.optString("selection");
                        diagnosticReport.accountRoute(controlRoute, selection);
                        updateSessionChrome();
                        updatePanelStatus();
                        refreshOperationsPage(true);
                        break;
                    }
                    case "accountWaiting":
                        showOverlay(getString(R.string.id_wait), getString(R.string.id_verify), null, null, getString(R.string.cancel_connect));
                        break;
                    case "accountApprovalSaved":
                        if (!record.id.isEmpty()) {
                            try {
                                store.secrets.saveIDApproval(record.id, AccountAddress.deviceId(record.address), ev);
                            } catch (Exception error) {
                                Toast.makeText(this, "本次连接已建立，无法保存设备授权", Toast.LENGTH_LONG).show();
                            }
                        }
                        break;
                    case "relayPath": {
                        updateRelayPath(ev.optString("state", ""), ev.optBoolean("viaTailnet", false));
                        updatePanelStatus();
                        break;
                    }
                    case "rtt": {
                        latestRttMs = ev.optDouble("milliseconds", -1);
                        diagnosticReport.roundTrip(latestRttMs);
                        updatePanelStatus();
                        break;
                    }
                    case "reconnecting": {
                        diagnosticReport.reconnecting();
                        clearDisconnectedSessionUi();
                        int attempt = ev.optInt("attempt", 1);
                        int secs = Math.max(1, (int) Math.ceil(ev.optDouble("delaySeconds", 1.0)));
                        String reason = ev.optString("reason", "连接已中断");
                        String message = reason + "\n" + secs + " 秒后自动重试 · 第 " + attempt + " 次";
                        showOverlay(getString(R.string.reconnecting), message, getString(R.string.retry_now),
                                () -> sendCommandJson("{\"op\":\"retryNow\"}"), getString(R.string.return_action));
                        break;
                    }
                    case "retryConnecting": {
                        int attempt = ev.optInt("attempt", 1);
                        showOverlay(getString(R.string.retry_attempt), "第 " + attempt + " 次 · " + record.endpointLabel(),
                                null, null, getString(R.string.cancel_connect));
                        break;
                    }
                    case "retryDeferred": {
                        diagnosticReport.reconnecting();
                        clearDisconnectedSessionUi();
                        showOverlay(getString(R.string.reconnect_wait), ev.optString("reason", ""),
                                getString(R.string.retry_now), () -> sendCommandJson("{\"op\":\"retryNow\"}"), getString(R.string.return_action));
                        break;
                    }
                    case "ended": {
                        diagnosticReport.end(!ev.optBoolean("localStop") && !ev.optBoolean("hostEnded"));
                        if (connected && supportsSessionLock && effectLockOnDisconnect && !ev.optBoolean("localStop")) {
                            Toast.makeText(this, "连接已中断，无法确认锁屏结果；重新连接后会显示被控端是否处于锁屏。", Toast.LENGTH_LONG).show();
                        }
                        clearDisconnectedSessionUi();
                        boolean canRetry = ev.optBoolean("retryable", false)
                                && !ev.optBoolean("localStop", false) && !ev.optBoolean("hostEnded", false);
                        String reason = connectionReason(ev, R.string.session_ended);
                        showOverlay(canRetry ? getString(R.string.connect_failed) : getString(R.string.session_ended), reason,
                                canRetry ? getString(R.string.retry_connect) : null, canRetry ? this::recreate : null, getString(R.string.return_action));
                        break;
                    }
                    default:
                        break;
                }
            }
        } catch (Exception ignored) {
        }
    }

    // MARK: - M-WP4 Audio, Displays, Quality, Effects, Unlock & Clipboard/Files

    private void toggleRemoteAudio() {
        if (supportsRemoteAudio && sessionHandle != 0) {
            if (!sessionAudio.setSystem(!sessionAudio.wantsSystem())) showAudioFocusUnavailable();
            if (!sessionAudio.wantsSystem()) remoteAudioEnabled = false;
            refreshOperationsPage(true);
        }
    }

    private void togglePeerVoice() {
        if (voiceAllowed("talkToViewer")) {
            if (!sessionAudio.setListening(!sessionAudio.isListening())) showAudioFocusUnavailable();
            refreshOperationsPage(true);
        }
    }

    private void showAudioFocusUnavailable() {
        Toast.makeText(this, "当前无法取得音频焦点", Toast.LENGTH_SHORT).show();
    }

    private void buildOperationsPanel() {
        operationsDismissLayer = new View(this);
        operationsDismissLayer.setOnTouchListener((view, event) -> {
            if (event.getActionMasked() == MotionEvent.ACTION_DOWN) closeOperations();
            return true;
        });
        operationsDismissLayer.setVisibility(View.GONE);
        stageLayout.addView(operationsDismissLayer, new FrameLayout.LayoutParams(-1, -1));
        operationsPanel = SessionWidgets.column(this);
        operationsPanel.setBackgroundColor(SessionPalette.PANEL);
        operationsHeader = new LinearLayout(this);
        operationsHeader.setGravity(Gravity.CENTER_VERTICAL);
        operationsPanel.addView(operationsHeader, new LinearLayout.LayoutParams(-1, dp(48)));
        operationsContent = SessionWidgets.column(this);
        operationsContent.setPadding(dp(19), 0, dp(19), dp(14));
        operationsContent.setClipToPadding(false);
        operationsScroll = new ScrollView(this);
        operationsScroll.setFillViewport(true);
        operationsScroll.addView(operationsContent, new ScrollView.LayoutParams(-1, -2));
        operationsPanel.addView(operationsScroll, new LinearLayout.LayoutParams(-1, 0, 1));
        operationsPanel.setVisibility(View.GONE);
        stageLayout.addView(operationsPanel);
        layoutOperationsPanel();
    }

    private void layoutOperationsPanel() {
        boolean landscape = getResources().getConfiguration().orientation == Configuration.ORIENTATION_LANDSCAPE;
        int screenWidth = getResources().getConfiguration().screenWidthDp;
        int screenHeight = getResources().getConfiguration().screenHeightDp;
        FrameLayout.LayoutParams lp = landscape
                ? new FrameLayout.LayoutParams(dp(Math.max(320, Math.min(420, Math.round(screenWidth * .34f)))), -1, Gravity.END)
                : new FrameLayout.LayoutParams(Math.min(dp(560), getResources().getDisplayMetrics().widthPixels),
                        dp(Math.max(300, Math.round(screenHeight * .36f))), Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL);
        operationsPanel.setLayoutParams(lp);
    }

    private void toggleOperations() {
        if (operationsVisible) {
            closeOperations();
        } else if (connected) {
            hideSoftKeyboard();
            operationsVisible = true;
            operationsPage = OperationsPage.ROOT;
            operationsDismissLayer.setVisibility(View.VISIBLE);
            operationsPanel.setVisibility(View.VISIBLE);
            refreshOperationsPage(false);
            operationsPanel.setAlpha(0f);
            operationsPanel.animate().alpha(1f).setDuration(140).start();
            updateSessionChrome();
        }
    }

    private void closeOperations() {
        if (!operationsVisible) return;
        operationsVisible = false;
        operationsPage = OperationsPage.ROOT;
        operationsDismissLayer.setVisibility(View.GONE);
        operationsPanel.setVisibility(View.GONE);
        panelStatus = null;
        updateSessionChrome();
    }

    private void openOperationsPage(OperationsPage page) {
        if (page == OperationsPage.DISPLAY && operationsPage != OperationsPage.RESOLUTION) {
            customBitrate = true;
            for (BitratePreset preset : BitratePreset.values()) {
                if (appliedMbps == preset.megabits) customBitrate = false;
            }
        }
        operationsPage = page;
        refreshOperationsPage(false);
    }

    private void backOperationsPage() {
        openOperationsPage(operationsPage.parent);
    }

    private void refreshOperationsPage(boolean preserveScroll) {
        if (!operationsVisible) return;
        int position = preserveScroll ? operationsScroll.getScrollY() : 0;
        operationsContent.removeAllViews();
        operationsHeader.removeAllViews();
        panelStatus = null;
        if (operationsPage == OperationsPage.ROOT) {
            operationsHeader.setVisibility(View.GONE);
            buildOperationsRoot();
        } else {
            operationsHeader.setVisibility(View.VISIBLE);
            TextView back = SessionWidgets.text(this, "‹", 32, SessionPalette.LABEL, false);
            back.setGravity(Gravity.CENTER);
            back.setContentDescription(getString(R.string.return_action));
            back.setOnClickListener(v -> backOperationsPage());
            operationsHeader.addView(back, new LinearLayout.LayoutParams(dp(48), dp(48)));
            TextView title = SessionWidgets.text(this, operationsPage.title, 18, SessionPalette.LABEL, false);
            title.setGravity(Gravity.CENTER);
            operationsHeader.addView(title, new LinearLayout.LayoutParams(0, dp(48), 1));
            operationsHeader.addView(new View(this), new LinearLayout.LayoutParams(dp(48), dp(48)));
            switch (operationsPage) {
                case DISPLAY -> buildDisplayPage();
                case RESOLUTION -> buildResolutionPage();
                case SECURITY -> buildSecurityPage();
                case MORE -> buildMorePage();
                case SYSTEM -> buildSystemPage();
                case CONNECTION -> buildConnectionPage();
                default -> {}
            }
        }
        operationsScroll.post(() -> operationsScroll.scrollTo(0, position));
    }

    private void addBlock(View view) {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(-1, -2);
        lp.topMargin = dp(14);
        operationsContent.addView(view, lp);
    }

    private void addSection(String title) {
        addBlock(SessionWidgets.text(this, title, 16, SessionPalette.SECONDARY, false));
    }

    private void buildOperationsRoot() {
        LinearLayout identity = new LinearLayout(this);
        identity.setGravity(Gravity.CENTER_VERTICAL);
        identity.addView(SessionWidgets.icon(this, R.drawable.qd_session_monitor, SessionPalette.LABEL),
                new LinearLayout.LayoutParams(dp(22), dp(22)));
        LinearLayout labels = SessionWidgets.column(this);
        TextView name = SessionWidgets.text(this, currentHostName(), 15, SessionPalette.LABEL, true);
        name.setSingleLine(true);
        name.setEllipsize(TextUtils.TruncateAt.END);
        labels.addView(name);
        panelStatus = SessionWidgets.text(this, "", 12, SessionPalette.SECONDARY, false);
        panelStatus.setSingleLine(true);
        panelStatus.setEllipsize(TextUtils.TruncateAt.END);
        labels.addView(panelStatus);
        LinearLayout.LayoutParams labelsParams = new LinearLayout.LayoutParams(0, -2, 1);
        labelsParams.leftMargin = dp(12);
        identity.addView(labels, labelsParams);
        identity.addView(SessionWidgets.text(this, "›", 24, SessionPalette.CHEVRON, false));
        identity.setOnClickListener(v -> openOperationsPage(OperationsPage.CONNECTION));
        operationsContent.addView(identity, new LinearLayout.LayoutParams(-1, dp(52)));
        updatePanelStatus();

        addSection(getString(R.string.panel_quick_actions));
        HorizontalScrollView tileScroll = new HorizontalScrollView(this);
        tileScroll.setHorizontalScrollBarEnabled(false);
        LinearLayout tiles = new LinearLayout(this);
        addTile(tiles, getString(R.string.end_remote), R.drawable.qd_session_exit, false, this::requestDisconnect);
        addTile(tiles, getString(R.string.panel_rotate), R.drawable.qd_session_rotate, false, this::rotateSession);
        if (collaboration.canDraw()) {
            addTile(tiles, "标注", R.drawable.qd_session_tools, collaboration.isDrawing(), () -> {
                boolean enabled = !collaboration.isDrawing();
                collaboration.setDrawing(enabled);
                syncGameKeys();
                if (enabled) closeOperations(); else refreshOperationsPage(true);
            });
            if (collaboration.isDrawing()) addTile(tiles, "清除标注", R.drawable.qd_session_tools, false, collaboration::clearInk);
        }
        if (supportsRemoteAudio) addTile(tiles, "系统声音", R.drawable.qd_session_audio, sessionAudio.wantsSystem(), this::toggleRemoteAudio);
        if (voiceAllowed("talkToViewer")) addTile(tiles, "接收语音", R.drawable.qd_session_audio, sessionAudio.isListening(), this::togglePeerVoice);
        if (hostCanControl) addTile(tiles, getString(R.string.view_only_label), R.drawable.qd_session_eye, viewOnly, this::toggleViewOnly);
        addTile(tiles, getString(R.string.panel_fullscreen), R.drawable.qd_session_fullscreen, false, () -> setToolsExpanded(false));
        tileScroll.addView(tiles);
        LinearLayout.LayoutParams stripParams = new LinearLayout.LayoutParams(-1, -2);
        stripParams.rightMargin = -dp(19);
        operationsContent.addView(tileScroll, stripParams);

        boolean control = canInjectControl();
        boolean display = supportsLiveSettings || !remoteDisplays.isEmpty();
        boolean security = supportsSessionEffects || (supportsSessionUnlock && hostCanControl) || control;
        boolean more = "macos".equals(hostPlatform) || supportsRecording || supportsChat || receivedFiles != null
                || supportsClipboardSync || (control && (supportsInputActions || supportsDesktopActions))
                || touchController.getZoomScale() > 1.02f;
        boolean system = control && allows("power") && (supportsLockScreenAction || supportsRestartSystem || supportsShutDownSystem);
        if (control) {
            addSection(getString(R.string.panel_input_mode));
            LinearLayout game = SessionWidgets.card(this);
            game.addView(SessionWidgets.switchRow(this, "游戏触屏键位", gameKeysEnabled, enabled -> {
                gameKeysEnabled = enabled;
                sendCommandJson("{\"op\":\"releaseInput\"}");
                clearAllStickyModifiers();
                if (enabled) {
                    collaboration.setDrawing(false);
                    closeOperations();
                }
                syncGameKeys();
            }));
            game.addView(SessionWidgets.row(this, 0, "预览与编辑键位", null, true, this::showGameKeyProfile));
            addBlock(game);
            LinearLayout card = SessionWidgets.card(this);
            boolean direct = touchController.getTouchMode() == TouchInputController.MODE_DIRECT_TOUCH;
            LinearLayout segments = SessionWidgets.segments(this, new String[] {
                    getString(R.string.panel_direct_touch), getString(R.string.panel_pointer)}, direct ? 0 : 1, index -> {
                int mode = index == 0 ? TouchInputController.MODE_DIRECT_TOUCH : TouchInputController.MODE_TRACKPAD;
                if (mode != touchController.getTouchMode()) {
                    virtualMouse.cancel();
                    expandedVirtualMouse = false;
                    collaboration.cancelGesture();
                    touchController.setTouchMode(mode);
                    updateSessionChrome();
                    refreshOperationsPage(true);
                }
            });
            segments.setMinimumHeight(dp(54));
            LinearLayout.LayoutParams segmentParams = new LinearLayout.LayoutParams(-1, -2);
            segmentParams.setMargins(dp(7), dp(7), dp(7), 0);
            card.addView(segments, segmentParams);
            card.addView(SessionWidgets.switchRow(this, getString(direct ? R.string.panel_virtual_mouse : R.string.panel_mouse_buttons),
                    direct ? showVirtualMouse : showPointerButtons, checked -> {
                        if (direct) {
                            showVirtualMouse = checked;
                            if (!checked) { virtualMouse.cancel(); expandedVirtualMouse = false; }
                        } else {
                            showPointerButtons = checked;
                        }
                        updateMouseControls();
                    }));
            addBlock(card);
        }
        if (display || security || more || system) addSection(getString(R.string.panel_session_settings));
        if (display || security || more) {
            LinearLayout nav = SessionWidgets.card(this);
            if (display) SessionWidgets.addRow(nav, SessionWidgets.row(this, R.drawable.qd_session_monitor, getString(R.string.panel_display), null, true,
                    () -> openOperationsPage(OperationsPage.DISPLAY)));
            if (security) SessionWidgets.addRow(nav, SessionWidgets.row(this, R.drawable.qd_session_security, getString(R.string.panel_security), null, true,
                    () -> openOperationsPage(OperationsPage.SECURITY)));
            if (more) SessionWidgets.addRow(nav, SessionWidgets.row(this, R.drawable.qd_session_more, getString(R.string.panel_more), null, true,
                    () -> openOperationsPage(OperationsPage.MORE)));
            addBlock(nav);
        }
        if (system) {
            LinearLayout card = SessionWidgets.card(this);
            SessionWidgets.addRow(card, SessionWidgets.row(this, R.drawable.qd_session_power, "系统快捷操作", null, true,
                    () -> openOperationsPage(OperationsPage.SYSTEM)));
            addBlock(card);
        }
    }

    private void addTile(LinearLayout tiles, String label, int icon, boolean selected, Runnable action) {
        LinearLayout tile = SessionWidgets.tile(this, label, icon, selected, action);
        tile.setMinimumHeight(dp(72));
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(dp(80), -2);
        if (tiles.getChildCount() != 0) lp.leftMargin = dp(9);
        tiles.addView(tile, lp);
    }

    private void buildDisplayPage() {
        if (supportsLiveSettings) {
            addSection("帧率与画面");
            LinearLayout frameCard = SessionWidgets.card(this);
            LinearLayout fps = SessionWidgets.segments(this, new String[] {"30 帧", "60 帧"}, appliedFps == 30 ? 0 : appliedFps == 60 ? 1 : -1,
                    index -> sendQuality(appliedLongestEdge, index == 0 ? 30 : 60, appliedMbps));
            LinearLayout.LayoutParams inner = new LinearLayout.LayoutParams(-1, dp(46));
            inner.setMargins(dp(5), dp(5), dp(5), dp(5));
            frameCard.addView(fps, inner);
            addBlock(frameCard);

            LinearLayout quality = SessionWidgets.card(this);
            LinearLayout selector = SessionWidgets.segments(this, new String[] {"预设画质", "自定义码率"}, customBitrate ? 1 : 0, index -> {
                customBitrate = index == 1;
                refreshOperationsPage(true);
            });
            LinearLayout.LayoutParams selectorParams = new LinearLayout.LayoutParams(-1, dp(46));
            selectorParams.setMargins(dp(5), dp(5), dp(5), dp(5));
            quality.addView(selector, selectorParams);
            if (customBitrate) {
                int[] rates = {1, 2, 3, 4, 5, 6, 8, 10, 12, 15, 20, 25, 30, 40, 50, 60};
                LinearLayout sliderRow = new LinearLayout(this);
                sliderRow.setGravity(Gravity.CENTER_VERTICAL);
                sliderRow.setPadding(dp(10), 0, dp(10), 0);
                SeekBar slider = new SeekBar(this);
                slider.setProgressBackgroundTintList(ColorStateList.valueOf(SessionPalette.SWITCH_OFF));
                slider.setProgressTintList(ColorStateList.valueOf(SessionPalette.ACCENT));
                slider.setThumbTintList(ColorStateList.valueOf(SessionPalette.ACCENT));
                slider.setMax(rates.length - 1);
                int nearest = 0;
                for (int i = 1; i < rates.length; i++) {
                    if (Math.abs(rates[i] - appliedMbps) < Math.abs(rates[nearest] - appliedMbps)) nearest = i;
                }
                slider.setProgress(nearest);
                slider.setContentDescription("自定义码率");
                TextView value = SessionWidgets.text(this, rates[nearest] + " Mbps", 14, SessionPalette.LABEL, false);
                slider.setOnSeekBarChangeListener(new SeekBar.OnSeekBarChangeListener() {
                    @Override public void onProgressChanged(SeekBar bar, int progress, boolean fromUser) { value.setText(rates[progress] + " Mbps"); }
                    @Override public void onStartTrackingTouch(SeekBar bar) {}
                    @Override public void onStopTrackingTouch(SeekBar bar) { sendQuality(appliedLongestEdge, appliedFps, rates[bar.getProgress()]); }
                });
                sliderRow.addView(slider, new LinearLayout.LayoutParams(0, dp(48), 1));
                sliderRow.addView(value);
                quality.addView(sliderRow);
            } else {
                int selected = -1;
                BitratePreset[] choices = BitratePreset.values();
                String[] labels = new String[choices.length];
                for (int i = 0; i < choices.length; i++) {
                    BitratePreset choice = choices[i];
                    labels[i] = choice.title + "\n" + choice.megabits + "M";
                    if (choice.megabits == appliedMbps) selected = i;
                }
                LinearLayout presets = SessionWidgets.segments(this, labels, selected, index -> {
                    BitratePreset choice = choices[index];
                    sendQuality(appliedLongestEdge, appliedFps, choice.megabits, choice.id);
                });
                LinearLayout.LayoutParams presetParams = new LinearLayout.LayoutParams(-1, dp(58));
                presetParams.setMargins(dp(5), 0, dp(5), dp(5));
                quality.addView(presets, presetParams);
            }
            addBlock(quality);
            addBlock(SessionWidgets.text(this, "使用流量时，预估消耗：约 " + Math.round(appliedMbps * 60.0 / 8 / 1.048576) + " MB/分钟",
                    14, SessionPalette.SECONDARY, false));
        }
        if (!remoteDisplays.isEmpty() || supportsLiveSettings) {
            addSection("多显示屏管理");
            LinearLayout screens = SessionWidgets.card(this);
            for (int i = 0; i < remoteDisplays.size(); i++) {
                DisplayItem display = remoteDisplays.get(i);
                LinearLayout row = radioRow("显示屏 " + (i + 1) + "（" + display.name + "）", display.id == selectedDisplayId,
                        () -> selectDisplay(display.id));
                SessionWidgets.addRow(screens, row, true);
            }
            if (supportsLiveSettings) SessionWidgets.addRow(screens, SessionWidgets.row(this, 0, "分辨率",
                    videoWidth + " × " + videoHeight, true, () -> openOperationsPage(OperationsPage.RESOLUTION)));
            addBlock(screens);
        }
    }

    private LinearLayout radioRow(String label, boolean checked, Runnable action) {
        LinearLayout row = new LinearLayout(this);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setMinimumHeight(dp(56));
        row.setPadding(dp(16), 0, dp(16), 0);
        RadioButton radio = new RadioButton(this);
        radio.setChecked(checked);
        radio.setButtonTintList(ColorStateList.valueOf(checked ? SessionPalette.ACCENT : SessionPalette.CHEVRON));
        radio.setClickable(false);
        row.addView(radio);
        TextView text = SessionWidgets.text(this, label, 17, SessionPalette.LABEL, false);
        text.setPadding(dp(8), 0, 0, 0);
        text.setMaxLines(2);
        text.setEllipsize(TextUtils.TruncateAt.END);
        row.addView(text, new LinearLayout.LayoutParams(0, -2, 1));
        row.setOnClickListener(v -> { if (!checked) action.run(); });
        row.setSelected(checked);
        return row;
    }

    private void buildResolutionPage() {
        addSection("画面最长边（像素）");
        LinearLayout card = SessionWidgets.card(this);
        for (long edge : new long[] {1280, 1920, 2560, 3840, 8192}) {
            SessionWidgets.addRow(card, radioRow(edge == 8192 ? "原分辨率" : String.valueOf(edge), edge == appliedLongestEdge, () -> {
                sendQuality(edge, appliedFps, appliedMbps);
                openOperationsPage(OperationsPage.DISPLAY);
            }));
        }
        addBlock(card);
    }

    private void sendQuality(long edge, long fps, long mbps) {
        sendQuality(edge, fps, mbps, null);
    }

    private void sendQuality(long edge, long fps, long mbps, String presetId) {
        try {
            JSONObject cmd = new JSONObject();
            cmd.put("op", "quality");
            cmd.put("longestEdge", edge);
            cmd.put("framesPerSecond", fps);
            cmd.put("megabits", mbps);
            cmd.put("presetId", presetId);
            NativeBridge.viewerCommand(sessionHandle, cmd.toString());
        } catch (JSONException ignored) {}
    }

    private void selectDisplay(long id) {
        screenshot.invalidate();
        collaboration.pendingDisplay(true);
        try {
            JSONObject cmd = new JSONObject();
            cmd.put("op", "selectDisplay");
            cmd.put("displayId", id);
            NativeBridge.viewerCommand(sessionHandle, cmd.toString());
        } catch (JSONException ignored) {}
    }

    private void buildSecurityPage() {
        if (supportsSessionEffects) {
            LinearLayout effects = SessionWidgets.card(this);
            SessionWidgets.addRow(effects, SessionWidgets.switchRow(this, "被控端静音", effectMuted,
                    value -> sendEffects(value, effectPrivacy, effectLockOnDisconnect, effectDimBuiltIn)));
            SessionWidgets.addRow(effects, SessionWidgets.switchRow(this, "隐私黑屏", effectPrivacy,
                    value -> sendEffects(effectMuted, value, effectLockOnDisconnect, effectDimBuiltIn)));
            boolean canToggleDim = (supportsDisplayDimming && builtInDisplayDimmable) || effectDimBuiltIn;
            String dimSubtitle = !supportsDisplayDimming
                    ? "当前被控端不支持"
                    : (!builtInDisplayDimmable && !effectDimBuiltIn
                            ? "非笔记本、合盖或无可调内屏时不可用"
                            : "关闭笔记本内建屏幕背光，锁屏与调度中心同样防窥");
            SessionWidgets.addRow(effects, SessionWidgets.switchRow(this, "笔记本内建屏幕亮度归零", dimSubtitle,
                    effectDimBuiltIn, canToggleDim,
                    value -> sendEffects(effectMuted, effectPrivacy, effectLockOnDisconnect, value)), true);
            if (supportsSessionLock) SessionWidgets.addRow(effects, SessionWidgets.switchRow(this, "断开后自动锁屏", effectLockOnDisconnect,
                    value -> sendEffects(effectMuted, effectPrivacy, value, effectDimBuiltIn)));
            addBlock(effects);
        }
        LinearLayout actions = SessionWidgets.card(this);
        if (supportsSessionUnlock && hostCanControl) SessionWidgets.addRow(actions,
                SessionWidgets.row(this, 0, "远端锁屏密码解锁", remoteScreenLocked ? "已锁屏" : null, true, this::showRemoteUnlockDialog));
        if (supportsSessionUnlock && hostCanControl && deviceMemoryKey != null) {
            boolean saved = store.secrets.loadUnlockPassword(deviceMemoryKey) != null;
            SessionWidgets.addRow(actions, SessionWidgets.switchRow(this, "自动解锁", saved, enabled -> {
                if (enabled) {
                    showAutoUnlockDialog();
                } else {
                    store.secrets.deleteUnlockPassword(deviceMemoryKey);
                    refreshOperationsPage(true);
                }
            }));
            if (saved) SessionWidgets.addRow(actions, SessionWidgets.switchRow(this, "不询问直接解锁",
                    store.secrets.unlocksWithoutAsking(deviceMemoryKey),
                    direct -> store.secrets.setUnlocksWithoutAsking(deviceMemoryKey, direct)));
        }
        if (canInjectControl()) SessionWidgets.addRow(actions, SessionWidgets.row(this, 0, "键入密码", null, true, this::showSecurePasswordDialog));
        if (actions.getChildCount() > 0) addBlock(actions);
    }

    private void sendEffects(boolean muted, boolean privacy, boolean lock, boolean dim) {
        boolean allowedLock = supportsSessionLock && lock;
        boolean allowedDim = supportsDisplayDimming && builtInDisplayDimmable && dim;
        if (effectsMemory != null) {
            effectsMemory.requested(SessionEffectsMemory.flags(effectMuted, effectPrivacy, effectLockOnDisconnect, effectDimBuiltIn),
                    SessionEffectsMemory.flags(muted, privacy, allowedLock, allowedDim));
        }
        postEffects(muted, privacy, allowedLock, allowedDim);
    }

    private void postEffects(boolean muted, boolean privacy, boolean lock, boolean dim) {
        try {
            JSONObject cmd = new JSONObject();
            cmd.put("op", "sessionEffects");
            cmd.put("muted", muted);
            cmd.put("privacy", privacy);
            cmd.put("lockOnDisconnect", lock);
            cmd.put("dimBuiltInDisplay", dim);
            NativeBridge.viewerCommand(sessionHandle, cmd.toString());
        } catch (JSONException ignored) {}
    }

    private void buildMorePage() {
        LinearLayout card = SessionWidgets.card(this);
        if ("macos".equals(hostPlatform)) {
            SessionWidgets.addRow(card, SessionWidgets.row(this, 0, getString(screenshot.actionTitle(sessionHandle)), null, true,
                    () -> screenshot.begin(sessionHandle, decoder)));
        }
        if (supportsRecording && sessionPermissions != null && allows("recording")) {
            boolean active = recordingBadge.getVisibility() == View.VISIBLE;
            SessionWidgets.addRow(card, SessionWidgets.row(this, 0, active ? getString(R.string.stop_recording) : "录制到本机",
                    active ? null : "H.264 视频", true, () -> {
                        if (active) sendCommandJson("{\"op\":\"stopRecording\"}");
                        else showRecordingRequest();
                    }));
        }
        if (supportsChat && sessionPermissions != null) {
            SessionWidgets.addRow(card, SessionWidgets.row(this, 0, "会话聊天", null, true,
                    () -> chat.show(this, allows("chat"), this::sendChatCommand)));
        }
        if (receivedFiles != null && exportingFiles == null && !savingReceivedFiles) {
            SessionWidgets.addRow(card, SessionWidgets.row(this, 0, "保存文件到所选目录",
                    receivedFiles.size() + " 项", true, this::chooseReceivedFilesDirectory));
        }
        if (supportsClipboardSync) SessionWidgets.addRow(card, SessionWidgets.row(this, 0, "剪贴板与文件", null, true, this::showClipboardAndFilesDialog));
        if (supportsInputActions && canInjectControl()) SessionWidgets.addRow(card,
                SessionWidgets.row(this, 0, "切换远端输入源", null, false,
                        () -> sendCommandJson("{\"op\":\"inputAction\",\"action\":\"switchInputSource\"}")));
        if (supportsDesktopActions && canInjectControl()) {
            SessionWidgets.addRow(card, SessionWidgets.row(this, 0, "远端桌面空间", null, false, null));
            LinearLayout buttons = new LinearLayout(this);
            buttons.setPadding(dp(12), 0, dp(12), dp(12));
            String overview = "windows".equals(hostPlatform) ? "窗口总览" : "调度中心";
            String[] labels = {"上一空间", overview, "下一空间"};
            String[] actions = {"previousSpace", "missionControl", "nextSpace"};
            for (int i = 0; i < labels.length; i++) {
                String action = actions[i];
                TextView button = SessionWidgets.text(this, labels[i], 15, SessionPalette.LABEL, false);
                button.setSingleLine(true);
                button.setGravity(Gravity.CENTER);
                button.setBackground(SessionWidgets.shape(this, SessionPalette.SEGMENT_TRACK, 8));
                button.setOnClickListener(v -> sendDesktopAction(action));
                LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(0, dp(44), 1);
                if (i > 0) params.leftMargin = dp(8);
                buttons.addView(button, params);
            }
            card.addView(buttons);
        }
        if (touchController.getZoomScale() > 1.02f) SessionWidgets.addRow(card,
                SessionWidgets.row(this, 0, "重置画面缩放", null, false, touchController::resetZoom));
        if (card.getChildCount() > 0) addBlock(card);
    }

    private void addExportPath(String path) {
        if (receivedFiles == null) receivedFiles = new ArrayList<>();
        if (!receivedFiles.contains(path)) receivedFiles.add(path);
    }

    private void showRecordingRequest() {
        new AlertDialog.Builder(this).setTitle("请求录制会话")
                .setMessage("对方同意后才会写入文件。保存 H.264 视频。声音和独立光标不写入。")
                .setNegativeButton(getString(R.string.cancel), null)
                .setPositiveButton("向对方请求", (d, w) -> sendCommandJson("{\"op\":\"startRecording\"}"))
                .show();
    }

    private void showRecordingState(JSONObject event) {
        String recordingState = event.optString("state");
        String indicator = switch (recordingState) {
            case "pending" -> "等待录制同意 · 取消";
            case "approved" -> "已同意 · 等待关键帧";
            case "writing" -> "正在录制 · 停止";
            default -> null;
        };
        recordingBadge.setText(indicator);
        recordingBadge.setVisibility(indicator == null ? View.GONE : View.VISIBLE);
        if (indicator != null) recordingBadge.bringToFront();
        JSONArray segments = event.optJSONArray("segments");
        int count = segments == null ? 0 : segments.length();
        for (int index = 0; index < count; index++) addExportPath(segments.optString(index));
        String error = event.isNull("error") ? "" : event.optString("error");
        String result = switch (recordingState) {
            case "denied" -> "录制未获同意";
            case "failed", "stopped" -> count > 0 ? "已完成 " + count + " 段，可选择保存目录" : "没有已完成的录制片段";
            default -> null;
        };
        if (result != null && started) {
            String message = error.isEmpty() ? result : error + "。 " + result;
            if (count > 0) {
                new AlertDialog.Builder(this).setTitle("录制结束").setMessage(message)
                        .setNegativeButton("稍后", null)
                        .setPositiveButton("选择目录", (d, w) -> chooseReceivedFilesDirectory())
                        .show();
            } else {
                showTransientMessage(message, SessionPalette.LABEL, 4000);
            }
        }
        refreshOperationsPage(true);
    }

    private void sendChatCommand(Boolean consent, String text) {
        try {
            JSONObject command = consent == null ? new JSONObject().put("op", "sendChat").put("text", text)
                    : new JSONObject().put("op", "chatConsent").put("allowed", consent);
            NativeBridge.viewerCommand(sessionHandle, command.toString());
        } catch (JSONException ignored) {}
    }

    private void buildSystemPage() {
        LinearLayout card = SessionWidgets.card(this);
        if (supportsLockScreenAction) SessionWidgets.addRow(card, SessionWidgets.row(this, R.drawable.qd_session_lock, "锁定桌面", null, false, () -> {
            sendDesktopAction("lockScreen");
            closeOperations();
        }));
        if (supportsRestartSystem) SessionWidgets.addRow(card, SessionWidgets.row(this, R.drawable.qd_session_restart, "重启电脑", null, false,
                () -> confirmSystemAction(true)));
        if (supportsShutDownSystem) SessionWidgets.addRow(card, SessionWidgets.row(this, R.drawable.qd_session_power, "关机", null, false,
                () -> confirmSystemAction(false)));
        addBlock(card);
    }

    private void confirmSystemAction(boolean restart) {
        new AlertDialog.Builder(this)
                .setTitle(restart ? "重启远端电脑？" : "关闭远端电脑？")
                .setMessage(restart
                        ? "远端电脑会请求所有应用退出后重新启动，未保存的内容可能丢失。重启期间连接会中断，远端重新登录并运行 QuietDesk 后才能再次连接。"
                        : "远端电脑会请求所有应用退出后关机，未保存的内容可能丢失。关机后需要在现场开机或使用网络唤醒，才能再次连接。")
                .setNegativeButton(getString(R.string.cancel), null)
                .setPositiveButton(restart ? "重启" : "关机", (dialog, which) -> {
                    if (sendDesktopAction(restart ? "restartSystem" : "shutDownSystem")) {
                        closeOperations();
                        showTransientMessage(restart ? "已发送重启请求" : "已发送关机请求", SessionPalette.LABEL, 2500);
                    }
                }).show();
    }

    private void closeSystemSummary() {
        if (systemSummaryDialog != null) systemSummaryDialog.dismiss();
        systemSummaryDialog = null;
    }

    private void showSystemSummary(JSONObject event) {
        closeSystemSummary();
        if (!started || sessionPermissions == null || !allows("systemSummary")) return;
        JSONObject summary = event.optJSONObject("summary");
        String message;
        if (summary == null) {
            if (event.isNull("failure")) return;
            message = "denied".equals(event.optString("failure")) ? "对方未允许查看系统摘要" : "未能获取系统摘要";
        } else {
            List<String> detail = new ArrayList<>();
            if (!summary.isNull("osVersion")) detail.add("系统版本  " + summary.optString("osVersion"));
            if (!summary.isNull("architecture")) detail.add("处理器架构  " + summary.optString("architecture"));
            if (!summary.isNull("hardwareModel")) detail.add("型号  " + summary.optString("hardwareModel"));
            if (!summary.isNull("logicalProcessors")) detail.add("逻辑处理器  " + summary.optInt("logicalProcessors"));
            if (!summary.isNull("memoryMib")) detail.add("内存  " + summary.optInt("memoryMib") + " MiB");
            message = String.join("\n", detail);
        }
        systemSummaryDialog = new AlertDialog.Builder(this).setTitle("远端系统摘要")
                .setMessage(message).setPositiveButton("关闭", null).show();
    }

    private void buildConnectionPage() {
        LinearLayout card = SessionWidgets.card(this);
        SessionWidgets.addRow(card, SessionWidgets.row(this, 0, getString(R.string.devices), currentHostName(), false, null));
        if (supportsSystemSummary && sessionPermissions != null) {
            boolean allowed = allows("systemSummary");
            SessionWidgets.addRow(card, SessionWidgets.row(this, 0, "远端系统摘要", allowed ? null : "等待对方许可",
                    allowed, allowed ? () -> sendCommandJson("{\"op\":\"systemSummary\"}") : null));
        }
        SessionWidgets.addRow(card, SessionWidgets.row(this, 0, "状态", "已连接", false, null));
        SessionWidgets.addRow(card, SessionWidgets.row(this, 0, "本机型号", Build.MODEL + " · Android " + Build.VERSION.RELEASE, false, null));
        SessionWidgets.addRow(card, SessionWidgets.row(this, 0, "实际线路", liveRouteLabel(), false, null));
        if (!rttLabel().isEmpty()) SessionWidgets.addRow(card, SessionWidgets.row(this, 0, "控制往返延迟", rttLabel(), false, null));
        String video = videoWidth + " × " + videoHeight;
        if (pictureReady && decoder != null && decoder.currentCodec() >= 0) video += switch (decoder.currentCodec()) { case 2 -> " · AV1"; case 1 -> " · HEVC"; default -> " · H.264"; };
        SessionWidgets.addRow(card, SessionWidgets.row(this, 0, "视频尺寸", video, false, null));
        if (mediaCommitted) SessionWidgets.addRow(card, SessionWidgets.row(this, 0, "媒体流", "已就绪", false, null));
        if (decoder != null) SessionWidgets.addRow(card, SessionWidgets.row(this, 0, "解码", decoder.diagnosticSummary(), false, null));
        SessionWidgets.addRow(card, SessionWidgets.row(this, 0, "输入", canInjectControl() ? "可控制" : "仅观看", false, null));
        if (remoteAudioEnabled) SessionWidgets.addRow(card, SessionWidgets.row(this, 0, "远端声音", "已开启", false, null));
        addBlock(card);
    }

    private boolean sendDesktopAction(String action) {
        boolean supported = switch (action) {
            case "showDesktop" -> supportsShowDesktop;
            case "lockScreen" -> supportsLockScreenAction && allows("power");
            case "restartSystem" -> supportsRestartSystem && allows("power");
            case "shutDownSystem" -> supportsShutDownSystem && allows("power");
            default -> supportsDesktopActions;
        };
        if (supported && canInjectControl()) {
            try {
                JSONObject cmd = new JSONObject();
                cmd.put("op", "desktopAction");
                cmd.put("action", action);
                return NativeBridge.viewerCommand(sessionHandle, cmd.toString()) == 0;
            } catch (Exception ignored) {
            }
        }
        return false;
    }

    private void sendUnlock(String password, boolean saved) {
        try {
            JSONObject cmd = new JSONObject();
            cmd.put("op", "unlockSession");
            cmd.put("password", password);
            savedUnlockPending = saved;
            NativeBridge.viewerCommand(sessionHandle, cmd.toString());
        } catch (Exception ignored) {
        }
    }

    /** On a connection that finds the computer locked, unlocks with the saved password or asks first. */
    private void offerSavedUnlock() {
        if (!remoteScreenLocked || !supportsSessionUnlock || !hostCanControl || deviceMemoryKey == null) return;
        String password = store.secrets.loadUnlockPassword(deviceMemoryKey);
        if (password == null) return;
        if (store.secrets.unlocksWithoutAsking(deviceMemoryKey)) {
            sendUnlock(password, true);
            return;
        }
        new AlertDialog.Builder(this)
                .setTitle("远端电脑已锁屏")
                .setMessage("是否使用保存的锁屏密码解锁？")
                .setPositiveButton("解锁", (d, w) -> {
                    String current = store.secrets.loadUnlockPassword(deviceMemoryKey);
                    if (current != null) sendUnlock(current, true);
                })
                .setNegativeButton(getString(R.string.cancel), null)
                .show();
    }

    private void showAutoUnlockDialog() {
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        int pad = dp(18);
        box.setPadding(pad, dp(12), pad, dp(4));
        final EditText input = new EditText(this);
        input.setHint("输入远端系统登录密码");
        input.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
        input.setSingleLine(true);
        box.addView(input);
        new AlertDialog.Builder(this)
                .setTitle("自动解锁")
                .setMessage("密码加密保存在本机，关闭自动解锁即删除。连接到锁屏的电脑时会询问是否解锁。")
                .setView(box)
                .setPositiveButton("保存", (d, w) -> {
                    String password = input.getText().toString();
                    input.setText("");
                    if (!password.isEmpty()) {
                        try {
                            store.secrets.saveUnlockPassword(deviceMemoryKey, password, false);
                        } catch (Exception error) {
                            Toast.makeText(this, "无法保存锁屏密码", Toast.LENGTH_SHORT).show();
                        }
                    }
                })
                .setOnDismissListener(d -> refreshOperationsPage(true))
                .show();
    }

    private void showRemoteUnlockDialog() {
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        int pad = dp(18);
        box.setPadding(pad, dp(12), pad, dp(4));

        final EditText pwdInput = new EditText(this);
        pwdInput.setHint("输入远端系统登录密码");
        pwdInput.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
        pwdInput.setSingleLine(true);
        box.addView(pwdInput);

        new AlertDialog.Builder(this)
                .setTitle("解锁远端锁屏")
                .setView(box)
                .setPositiveButton("解锁", (d, w) -> {
                    String pwd = pwdInput.getText().toString();
                    pwdInput.setText("");
                    if (!pwd.isEmpty()) sendUnlock(pwd, false);
                })
                .setNegativeButton(getString(R.string.cancel), null)
                .show();
    }

    private void showClipboardAndFilesDialog() {
        String remoteHint = remoteClipboardKind.isEmpty() ? "" : ("（远端当前：" + remoteClipboardKind + "）");
        String[] items = new String[] {
            "发送本机当前剪贴板文本到远端",
            "手动输入文本发送到远端剪贴板",
            "拉取远端剪贴板内容到本机" + remoteHint,
            "选择本机文件发送到远端…"
        };
        new AlertDialog.Builder(this)
                .setTitle("按需剪贴板与文件传输")
                .setItems(items, (d, which) -> {
                    switch (which) {
                        case 0:
                            pushSystemClipboardToRemote();
                            break;
                        case 1:
                            showManualClipboardTextDialog();
                            break;
                        case 2:
                            sendCommandJson("{\"op\":\"pullRemoteClipboard\"}");
                            break;
                        case 3:
                            launchSendFilesPicker();
                            break;
                        default:
                            break;
                    }
                })
                .setNegativeButton("关闭", null)
                .show();
    }

    private void pushSystemClipboardToRemote() {
        ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
        if (cm == null || !cm.hasPrimaryClip() || cm.getPrimaryClip() == null
                || cm.getPrimaryClip().getItemCount() == 0) {
            Toast.makeText(this, "本机剪贴板当前没有可读文本", Toast.LENGTH_SHORT).show();
            return;
        }
        CharSequence text = cm.getPrimaryClip().getItemAt(0).coerceToText(this);
        if (text == null || text.length() == 0) {
            Toast.makeText(this, "本机剪贴板文本为空", Toast.LENGTH_SHORT).show();
            return;
        }
        try {
            JSONObject cmd = new JSONObject();
            cmd.put("op", "pushClipboardText");
            cmd.put("text", text.toString());
            NativeBridge.viewerCommand(sessionHandle, cmd.toString());
            Toast.makeText(this, "已发送剪贴板文本到远端", Toast.LENGTH_SHORT).show();
        } catch (Exception ignored) {
        }
    }

    private void showManualClipboardTextDialog() {
        final EditText input = new EditText(this);
        input.setHint("输入要写入远端剪贴板的文本");
        new AlertDialog.Builder(this)
                .setTitle("发送文本到远端剪贴板")
                .setView(input)
                .setPositiveButton("发送", (d, w) -> {
                    String val = input.getText().toString();
                    if (!val.isEmpty()) {
                        try {
                            JSONObject cmd = new JSONObject();
                            cmd.put("op", "pushClipboardText");
                            cmd.put("text", val);
                            NativeBridge.viewerCommand(sessionHandle, cmd.toString());
                        } catch (Exception ignored) {
                        }
                    }
                })
                .setNegativeButton(getString(R.string.cancel), null)
                .show();
    }

    private void launchSendFilesPicker() {
        Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT);
        intent.addCategory(Intent.CATEGORY_OPENABLE);
        intent.setType("*/*");
        intent.putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true);
        startActivityForResult(intent, REQ_PICK_SEND_FILES);
    }

    private void chooseReceivedFilesDirectory() {
        if (receivedFiles == null || exportingFiles != null || savingReceivedFiles) return;
        exportingFiles = new ArrayList<>(receivedFiles);
        try {
            startActivityForResult(new Intent(Intent.ACTION_OPEN_DOCUMENT_TREE), REQ_PICK_SAVE_FILES);
        } catch (android.content.ActivityNotFoundException error) {
            exportingFiles = null;
            Toast.makeText(this, "系统文件选择器不可用", Toast.LENGTH_SHORT).show();
        }
    }

    private void saveReceivedFiles(Uri directory) {
        ArrayList<String> batch = exportingFiles;
        exportingFiles = null;
        if (batch == null || directory == null || !DocumentsContract.isTreeUri(directory)) {
            refreshOperationsPage(true);
            return;
        }
        savingReceivedFiles = true;
        refreshOperationsPage(true);
        new Thread(() -> {
            ArrayList<String> remaining = ReceivedFileExport.save(getContentResolver(), directory, batch);
            runOnUiThread(() -> {
                savingReceivedFiles = false;
                if (receivedFiles != null) {
                    batch.removeAll(remaining);
                    receivedFiles.removeAll(batch);
                    if (receivedFiles.isEmpty()) receivedFiles = null;
                }
                if (!isDestroyed()) {
                    refreshOperationsPage(true);
                    int saved = batch.size();
                    String message = remaining.isEmpty() ? "已保存 " + saved + " 项"
                            : "已保存 " + saved + " 项，另有 " + remaining.size() + " 项未完成，可重新选择保存位置";
                    Toast.makeText(this, message, Toast.LENGTH_LONG).show();
                }
            });
        }, "quietdesk-file-export").start();
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode == REQ_PICK_SCREENSHOT) {
            screenshot.pickerResult(sessionHandle, resultCode, data);
            return;
        }
        if (requestCode == REQ_PICK_SAVE_FILES) {
            saveReceivedFiles(resultCode == RESULT_OK && data != null ? data.getData() : null);
            return;
        }
        if (requestCode != REQ_PICK_SEND_FILES || resultCode != Activity.RESULT_OK || data == null || sessionHandle == 0) {
            return;
        }
        final List<Uri> uris = new ArrayList<>();
        if (data.getClipData() != null) {
            ClipData clip = data.getClipData();
            for (int i = 0; i < clip.getItemCount(); i++) {
                Uri u = clip.getItemAt(i).getUri();
                if (u != null) uris.add(u);
            }
        } else if (data.getData() != null) {
            uris.add(data.getData());
        }
        if (uris.isEmpty()) {
            return;
        }
        new Thread(() -> stageAndSendPickedUris(uris), "quietdesk-file-stage").start();
    }

    private void stageAndSendPickedUris(List<Uri> uris) {
        File stageRoot = new File(getCacheDir(), "outgoing_files_" + System.currentTimeMillis());
        stageRoot.mkdirs();
        JSONArray paths = new JSONArray();
        byte[] buf = new byte[64 * 1024];

        for (int i = 0; i < uris.size(); i++) {
            Uri uri = uris.get(i);
            String name = queryDisplayName(uri, "file-" + (i + 1));
            File dst = new File(stageRoot, sanitizeFileName(name));
            try (InputStream in = getContentResolver().openInputStream(uri);
                 FileOutputStream out = new FileOutputStream(dst)) {
                if (in == null) continue;
                int n;
                while ((n = in.read(buf)) > 0) {
                    out.write(buf, 0, n);
                }
                paths.put(dst.getAbsolutePath());
            } catch (Exception ignored) {
            }
        }

        if (paths.length() == 0 || sessionHandle == 0) {
            return;
        }
        try {
            JSONObject cmd = new JSONObject();
            cmd.put("op", "sendFiles");
            cmd.put("paths", paths);
            NativeBridge.viewerCommand(sessionHandle, cmd.toString());
            runOnUiThread(() -> Toast.makeText(
                    this, "正在向远端发送 " + paths.length() + " 个文件…", Toast.LENGTH_SHORT).show());
        } catch (Exception ignored) {
        }
    }

    private String queryDisplayName(Uri uri, String fallback) {
        try (Cursor c = getContentResolver().query(uri, new String[] {OpenableColumns.DISPLAY_NAME}, null, null, null)) {
            if (c != null && c.moveToFirst()) {
                String val = c.getString(0);
                if (val != null && !val.trim().isEmpty()) {
                    return val.trim();
                }
            }
        } catch (Exception ignored) {
        }
        return fallback;
    }

    private static String sanitizeFileName(String raw) {
        String cleaned = raw.replace('/', '_').replace('\\', '_').replace('\0', '_').trim();
        if (cleaned.isEmpty() || ".".equals(cleaned) || "..".equals(cleaned)) {
            return "file.bin";
        }
        return cleaned;
    }

    private void showIncomingFileOfferDialog(JSONObject ev) {
        JSONArray names = ev.optJSONArray("names");
        long bytes = ev.optLong("bytes", 0L);
        int entries = ev.optInt("entries", 1);
        StringBuilder sb = new StringBuilder();
        sb.append("远端请求发送 ").append(entries).append(" 个项目（共 ")
                .append(formatBytes(bytes)).append("）：\n\n");
        if (names != null) {
            int limit = Math.min(names.length(), 6);
            for (int i = 0; i < limit; i++) {
                sb.append("• ").append(names.optString(i, "文件")).append('\n');
            }
            if (names.length() > limit) {
                sb.append("…等 ").append(names.length()).append(" 项\n");
            }
        }
        final boolean[] responded = new boolean[] {false};
        new AlertDialog.Builder(this)
                .setTitle("接收远端文件确认")
                .setMessage(sb.toString().trim())
                .setPositiveButton("接收", (d, w) -> {
                    responded[0] = true;
                    sendCommandJson("{\"op\":\"respondFileOffer\",\"accept\":true}");
                })
                .setNegativeButton(getString(R.string.deny), (d, w) -> {
                    responded[0] = true;
                    sendCommandJson("{\"op\":\"respondFileOffer\",\"accept\":false}");
                })
                .setOnCancelListener(d -> {
                    if (!responded[0]) {
                        sendCommandJson("{\"op\":\"respondFileOffer\",\"accept\":false}");
                    }
                })
                .show();
    }

    private File receivedDownloadsDir() {
        File ext = getExternalFilesDir(null);
        File dir = new File(ext != null ? ext : getFilesDir(), "ReceivedFiles");
        if (!dir.exists()) {
            dir.mkdirs();
        }
        return dir;
    }

    private static String formatBytes(long bytes) {
        if (bytes < 1024) return bytes + " B";
        if (bytes < 1024 * 1024) return String.format(Locale.US, "%.1f KB", bytes / 1024.0);
        return String.format(Locale.US, "%.2f MB", bytes / (1024.0 * 1024.0));
    }

    private void updateRelayPath(String state, boolean viaTailnet) {
        if (viaTailnet) {
            diagnosticReport.route(DiagnosticReport.Route.tailnet);
            String name = state.startsWith("headscale") ? "Headscale" : "Tailscale";
            String mode = state.substring(Math.min(name.length(), state.length()));
            if (mode.equals("Direct")) {
                relayPathStatus = name + " · P2P 直连";
            } else if (mode.startsWith("Derp")) {
                relayPathStatus = name + " · DERP 中继";
            } else {
                relayPathStatus = name;
            }
            return;
        }
        relayPathStatus = switch (state) {
            case "directHost" -> relayDiagnosticPath("打洞直连 · 局域网");
            case "directSrflx", "directPrflx" -> relayDiagnosticPath("打洞直连 · P2P");
            case "checking" -> relayDiagnosticPath("中继 · 正在探测直连");
            case "relayFaster", "relay", "unreachable" -> relayDiagnosticPath("自建中继");
            case "relayProxy" -> relayDiagnosticPath("自建中继 · 出站代理 · 代理端 DNS");
            case "directProxy" -> {
                diagnosticReport.route(DiagnosticReport.Route.direct);
                yield "设备直连 · 出站代理 · 代理端 DNS";
            }
            case "direct" -> {
                diagnosticReport.route(DiagnosticReport.Route.direct);
                yield "";
            }
            default -> relayPathStatus;
        };
    }

    private String relayDiagnosticPath(String label) {
        diagnosticReport.route(DiagnosticReport.Route.relay);
        return label;
    }

    private String liveRouteLabel() {
        String route = relayPathStatus.isEmpty() ? "直连" : relayPathStatus;
        return record.tcpOnly ? route + " · TCP" : route;
    }

    private String rttLabel() {
        return latestRttMs >= 0 && Double.isFinite(latestRttMs)
                ? String.format(Locale.US, "%.0f ms", latestRttMs) : "";
    }

    private void updatePanelStatus() {
        if (!connected || panelStatus == null) return;
        String latency = rttLabel();
        String status = liveRouteLabel();
        if (!latency.isEmpty()) {
            status += " · " + latency;
        }
        if (viewOnly || !hostCanControl) {
            status += " · " + getString(R.string.view_only_label);
        }
        panelStatus.setText(status);
    }

    private String currentHostName() {
        return hostName.isEmpty() ? record.displayTitle() : hostName;
    }

    private void clearDisconnectedSessionUi() {
        if (accountPINDialog != null) accountPINDialog.dismiss();
        gameKeysEnabled = false;
        clearGameKeys();
        collaboration.reset();
        collaborationCapabilities = null;
        touchController.cancelInteractions();
        virtualMouse.cancel();
        closeOperations();
        connected = false;
        refreshVoicePermissions();
        pictureReady = false;
        mediaCommitted = false;
        remoteAudioEnabled = false;
        latestRttMs = -1;
        relayPathStatus = "";
        clearAllStickyModifiers();
        hideSoftKeyboard();
        touchController.releasePointerCaptureIfHeld();
        cursorView.setCursorVisible(false);
        if (sessionAudio != null) sessionAudio.suspend();
        updateSessionChrome();
    }

    private void applyAspectFitLayout() {
        int containerW = stageLayout.getWidth();
        int containerH = stageLayout.getHeight();
        collaboration.geometry(videoWidth, videoHeight);
        if (containerW <= 0 || containerH <= 0 || videoWidth <= 0 || videoHeight <= 0) {
            return;
        }
        double scale = Math.min((double) containerW / videoWidth, (double) containerH / videoHeight);
        int targetW = Math.max(2, (int) Math.round(videoWidth * scale));
        int targetH = Math.max(2, (int) Math.round(videoHeight * scale));
        for (View v : new View[] {surfaceView, cursorView, collaboration}) {
            FrameLayout.LayoutParams lp = (FrameLayout.LayoutParams) v.getLayoutParams();
            if (lp.width != targetW || lp.height != targetH) {
                lp.width = targetW;
                lp.height = targetH;
                lp.gravity = Gravity.CENTER;
                v.setLayoutParams(lp);
            }
        }
        cursorView.post(touchController::onStageLayoutChanged);
    }

    private void showOverlay(String title, String message, String retryLabel,
                             Runnable retry, String returnLabel) {
        overlayTitle.setText(title);
        overlayMessage.setText(message == null ? "" : message);
        overlayMessage.setVisibility(overlayMessage.length() == 0 ? View.GONE : View.VISIBLE);
        retryAction = retry;
        retryButton.setText(retryLabel);
        retryButton.setVisibility(retry != null ? View.VISIBLE : View.GONE);
        returnButton.setText(returnLabel);
        centerOverlay.setVisibility(View.VISIBLE);
    }

    private void sendCommandJson(String json) {
        if (sessionHandle != 0) {
            NativeBridge.viewerCommand(sessionHandle, json);
        }
    }

    private void stopDecoder() {
        if (collaboration != null) collaboration.presented(null);
        if (decoder != null) {
            decoder.stop();
            decoder = null;
        }
    }

    @SuppressWarnings("deprecation")
    private void enterImmersiveFullscreen() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            WindowInsetsController controller = getWindow().getInsetsController();
            if (controller != null) {
                controller.hide(WindowInsets.Type.statusBars() | WindowInsets.Type.navigationBars());
                controller.setSystemBarsBehavior(WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
            }
        } else {
            getWindow().getDecorView().setSystemUiVisibility(
                    View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                            | View.SYSTEM_UI_FLAG_FULLSCREEN
                            | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                            | View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                            | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION);
        }
    }

    private int dp(float value) { return SessionWidgets.dp(this, value); }
}
