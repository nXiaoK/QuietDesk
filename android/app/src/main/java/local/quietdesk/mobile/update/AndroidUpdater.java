package local.quietdesk.mobile.update;

import local.quietdesk.mobile.MobileStrings;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.MobileUi;
import android.app.Activity;
import android.app.AlertDialog;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageInfo;
import android.content.pm.PackageInstaller;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.net.Uri;
import android.os.Build;
import android.os.SystemClock;
import android.provider.Settings;
import android.util.TypedValue;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.Locale;
import javax.net.ssl.HttpsURLConnection;
import local.quietdesk.mobile.core.NativeBridge;
import local.quietdesk.mobile.host.HostCaptureService;
import local.quietdesk.mobile.session.SessionActivity;
import org.json.JSONObject;

/**
 * Ed25519-verified in-app updater for QuietDesk Android (`QuietDesk-android-update.json`).
 * Verifies domain-separated signatures and exact SHA-256 digests via `quietdesk-core`, and
 * stages upgrades through `PackageInstaller.Session` strictly when no remote session is active.
 */
public final class AndroidUpdater {
    private static final String PREFS = "quietdesk_updater_prefs";
    private static final String KEY_AUTO_CHECK = "auto_check_enabled";
    private static final String KEY_LAST_CHECK_MS = "last_check_epoch_ms";
    private static final String KEY_LAST_FAIL_MS = "last_fail_epoch_ms";

    private static final int MAX_ENVELOPE_BYTES = 64 * 1024;
    private static final long MAX_APK_BYTES = 64L * 1024L * 1024L;
    private static final long DAILY_MS = 24L * 60L * 60L * 1000L;
    private static final long FAIL_RETRY_MS = 60L * 60L * 1000L;
    private static final long POST_SESSION_COOLDOWN_MS = 10_000L;

    private static final long PROCESS_LAUNCH_ELAPSED_MS = SystemClock.elapsedRealtime();

    private AndroidUpdater() {}

    public static void maybeAutoCheckWhenIdle(Activity activity) {
        if (!isIdleForUpdate()) {
            return;
        }
        if (SystemClock.elapsedRealtime() - PROCESS_LAUNCH_ELAPSED_MS < 120_000L) {
            return;
        }
        SharedPreferences prefs = activity.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        if (!prefs.getBoolean(KEY_AUTO_CHECK, true)) {
            return;
        }
        long now = System.currentTimeMillis();
        long lastFail = prefs.getLong(KEY_LAST_FAIL_MS, 0L);
        if (lastFail > 0 && (now - lastFail) < FAIL_RETRY_MS) {
            return;
        }
        long lastCheck = prefs.getLong(KEY_LAST_CHECK_MS, 0L);
        if (lastCheck > 0 && (now - lastCheck) < DAILY_MS) {
            return;
        }
        new Thread(() -> checkInternal(activity, false, null)).start();
    }

    public static void showUpdateDialog(Activity activity) {
        SharedPreferences prefs = activity.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        String[] verAndBuild = readInstalledVersion(activity);

        ScrollView scroll = new ScrollView(activity);
        LinearLayout root = new LinearLayout(activity);
        root.setOrientation(LinearLayout.VERTICAL);
        int pad = dp(activity, 16);
        root.setPadding(pad, pad, pad, pad);

        TextView currentView = new TextView(activity);
        currentView.setText(activity.getString(R.string.updater_installed, verAndBuild[0], verAndBuild[1], primaryAbi()));
        currentView.setTextSize(TypedValue.COMPLEX_UNIT_SP, 14);
        root.addView(currentView);

        CheckBox autoCheck = new CheckBox(activity);
        autoCheck.setText(activity.getString(R.string.updater_daily));
        autoCheck.setChecked(prefs.getBoolean(KEY_AUTO_CHECK, true));
        autoCheck.setOnCheckedChangeListener((b, on) -> prefs.edit().putBoolean(KEY_AUTO_CHECK, on).apply());
        root.addView(autoCheck);

        CheckBox beta = new CheckBox(activity);
        beta.setText(activity.getString(R.string.updater_beta));
        beta.setChecked(prefs.getBoolean(AndroidRollout.BETA, false));
        root.addView(beta);

        TextView statusView = new TextView(activity);
        statusView.setText(activity.getString(R.string.updater_help));
        statusView.setTextColor(Color.parseColor("#5B6B82"));
        statusView.setPadding(0, dp(activity, 10), 0, dp(activity, 8));
        root.addView(statusView);

        LinearLayout actionBox = new LinearLayout(activity);
        actionBox.setOrientation(LinearLayout.VERTICAL);
        root.addView(actionBox);

        int[] generation = {0};
        beta.setOnCheckedChangeListener((b, on) -> {
            synchronized (AndroidRollout.class) {
                prefs.edit().putBoolean(AndroidRollout.BETA, on)
                        .remove(KEY_LAST_CHECK_MS).remove(KEY_LAST_FAIL_MS).apply();
            }
            generation[0]++;
            actionBox.removeAllViews();
            statusView.setTextColor(Color.parseColor("#5B6B82"));
            statusView.setText(activity.getString(R.string.updater_help));
        });

        scroll.addView(root);
        AlertDialog dialog = MobileUi.alert(activity)
                .setTitle(activity.getString(R.string.updater_title))
                .setView(scroll)
                .setNeutralButton(activity.getString(R.string.updater_check), null)
                .setPositiveButton(activity.getString(R.string.acct_close), null)
                .create();

        dialog.setOnShowListener(d -> {
            Button checkBtn = dialog.getButton(AlertDialog.BUTTON_NEUTRAL);
            if (checkBtn != null) {
                checkBtn.setOnClickListener(v -> {
                    int check = ++generation[0];
                    statusView.setText(activity.getString(R.string.updater_verifying));
                    actionBox.removeAllViews();
                    new Thread(() -> checkInternal(activity, true, new UiSink() {
                        @Override
                        public void onStatus(String message, int color) {
                            activity.runOnUiThread(() -> {
                                if (generation[0] != check) return;
                                statusView.setText(message);
                                statusView.setTextColor(color);
                            });
                        }

                        @Override
                        public void onAvailable(JSONObject info, AndroidRollout.Selection selection) {
                            activity.runOnUiThread(() -> {
                                if (generation[0] == check) {
                                    renderAvailableActions(activity, prefs, statusView, actionBox, info, selection);
                                }
                            });
                        }
                    })).start();
                });
            }
        });
        dialog.show();
    }

    private interface UiSink {
        void onStatus(String message, int color);

        void onAvailable(JSONObject verifiedInfo, AndroidRollout.Selection selection);
    }

    private static void checkInternal(Activity activity, boolean manual, UiSink sink) {
        SharedPreferences prefs = activity.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        String[] verAndBuild = readInstalledVersion(activity);
        try {
            AndroidRollout.Selection selection = AndroidRollout.refresh(prefs, verAndBuild);
            UpdateTarget target = selection.target();
            if (target == null) {
                prefs.edit().putLong(KEY_LAST_CHECK_MS, System.currentTimeMillis()).putLong(KEY_LAST_FAIL_MS, 0L).apply();
                if (sink != null) {
                    sink.onStatus(activity.getString(selection.paused() ? R.string.updater_paused
                            : R.string.updater_no_offer), Color.parseColor("#5B6B82"));
                }
                return;
            }

            HttpURLConnection conn = openSafeHttpsWithRedirects(target.manifestURL());
            byte[] rawEnvelope;
            try {
                rawEnvelope = readEnvelope(conn);
            } finally {
                conn.disconnect();
            }
            if (!target.matchesEnvelope(rawEnvelope)) throw AndroidRollout.changed();
            JSONObject verifyReq = new JSONObject();
            verifyReq.put("envelopeJson", new String(rawEnvelope, StandardCharsets.UTF_8));
            verifyReq.put("currentVersion", verAndBuild[0]);
            verifyReq.put("currentBuild", Long.parseLong(verAndBuild[1]));
            verifyReq.put("sdkInt", Build.VERSION.SDK_INT);
            verifyReq.put("abi", primaryAbi());
            verifyReq.put("packageName", activity.getPackageName());

            JSONObject res = new JSONObject(NativeBridge.verifyAndroidUpdate(verifyReq.toString()));
            if (!res.optBoolean("ok", false)) {
                prefs.edit().putLong(KEY_LAST_FAIL_MS, System.currentTimeMillis()).apply();
                if (sink != null) {
                    String detail = res.optString("error", activity.getString(R.string.updater_unknown_error));
                    sink.onStatus(activity.getString(R.string.updater_verify_failed, detail), Color.parseColor("#C92A2A"));
                }
                return;
            }
            selection.requireCurrent(prefs);
            String availability = res.getString("availability");
            if ("available".equals(availability) && !target.matchesPackage(
                    res.getString("version"), res.getLong("build"), res.getString("matchedAbi"),
                    res.getString("url"), res.getString("releaseNotesURL"))) {
                throw AndroidRollout.changed();
            }
            prefs.edit()
                    .putLong(KEY_LAST_CHECK_MS, System.currentTimeMillis())
                    .putLong(KEY_LAST_FAIL_MS, 0L)
                    .apply();

            if ("upToDate".equals(availability)) {
                if (sink != null) {
                    sink.onStatus(activity.getString(R.string.updater_latest, verAndBuild[0]), Color.parseColor("#1B873F"));
                }
                return;
            }
            if ("requiresNewerAndroid".equals(availability)) {
                if (sink != null) {
                    sink.onStatus(
                            activity.getString(R.string.updater_requires_android, res.optInt("minimumSdkInt", 29)),
                            Color.parseColor("#C26B00"));
                }
                return;
            }
            if ("manualRequired".equals(availability)) {
                if (sink != null) {
                    sink.onStatus(activity.getString(R.string.updater_manual), Color.parseColor("#C26B00"));
                }
                return;
            }

            if (!"available".equals(availability)) throw AndroidRollout.changed();
            String newVer = res.getString("version");
            String skipped = prefs.getString(selection.skippedVersionKey(), "");
            if (!manual && newVer.equals(skipped)) {
                return;
            }
            if (sink != null) {
                sink.onAvailable(res, selection);
            } else if (isIdleForUpdate()) {
                activity.runOnUiThread(() -> {
                    if (selection.channel().equals(AndroidRollout.channel(prefs))) {
                        promptIdleUpdateFound(activity, prefs, res, selection);
                    }
                });
            }
        } catch (Exception e) {
            prefs.edit().putLong(KEY_LAST_FAIL_MS, System.currentTimeMillis()).apply();
            if (sink != null) {
                sink.onStatus(activity.getString(R.string.updater_check_failed, e.getMessage()), Color.parseColor("#C92A2A"));
            }
        }
    }

    private static void renderAvailableActions(
            Activity activity,
            SharedPreferences prefs,
            TextView statusView,
            LinearLayout actionBox,
            JSONObject info,
            AndroidRollout.Selection selection) {
        String ver = info.optString("version");
        long build = info.optLong("build");
        long size = info.optLong("size");
        String sha256 = info.optString("sha256");
        String notes = info.optString("notes", "");
        String url = info.optString("url");
        String notesUrl = info.optString("releaseNotesURL");

        String summary = activity.getString(R.string.updater_summary,
                ver,
                build,
                size / (1024.0 * 1024.0),
                sha256,
                notes.isEmpty() ? "" : ("\n\n" + notes));
        statusView.setText(summary);
        statusView.setTextColor(Color.parseColor("#182232"));

        actionBox.removeAllViews();
        Button installBtn = new Button(activity);
        installBtn.setText(activity.getString(R.string.updater_install));
        installBtn.setOnClickListener(v -> downloadAndInstallApk(
                activity, url, size, sha256, statusView, installBtn, prefs, selection));
        actionBox.addView(installBtn);

        if (!notesUrl.isEmpty()) {
            Button webBtn = new Button(activity);
            webBtn.setText(activity.getString(R.string.updater_release_page));
            webBtn.setOnClickListener(v -> activity.startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse(notesUrl))));
            actionBox.addView(webBtn);
        }

        Button skipBtn = new Button(activity);
        skipBtn.setText(activity.getString(R.string.updater_skip));
        skipBtn.setOnClickListener(v -> {
            prefs.edit().putString(selection.skippedVersionKey(), ver).apply();
            Toast.makeText(activity, activity.getString(R.string.updater_skipped, ver), Toast.LENGTH_SHORT).show();
        });
        actionBox.addView(skipBtn);
    }

    private static void promptIdleUpdateFound(Activity activity, SharedPreferences prefs, JSONObject info, AndroidRollout.Selection selection) {
        if (activity.isFinishing() || !isIdleForUpdate()) {
            return;
        }
        String ver = info.optString("version");
        String notes = info.optString("notes", "");
        MobileUi.alert(activity)
                .setTitle(activity.getString(R.string.updater_found, ver))
                .setMessage(notes.isEmpty() ? activity.getString(R.string.updater_verified_prompt) : notes)
                .setNegativeButton(activity.getString(R.string.updater_skip_prompt),
                        (d, w) -> prefs.edit().putString(selection.skippedVersionKey(), ver).apply())
                .setNeutralButton(activity.getString(R.string.updater_later), null)
                .setPositiveButton(activity.getString(R.string.updater_view), (d, w) -> showUpdateDialog(activity))
                .show();
    }

    private static void downloadAndInstallApk(
            Activity activity,
            String apkUrl,
            long expectedSize,
            String expectedSha256,
            TextView statusView,
            Button triggerBtn,
            SharedPreferences prefs,
            AndroidRollout.Selection selection) {
        if (!isIdleForUpdate()) {
            Toast.makeText(activity, activity.getString(R.string.updater_busy), Toast.LENGTH_LONG).show();
            return;
        }
        if (!activity.getPackageManager().canRequestPackageInstalls()) {
            Intent permIntent = new Intent(
                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:" + activity.getPackageName()));
            Toast.makeText(activity, activity.getString(R.string.updater_permission), Toast.LENGTH_LONG).show();
            activity.startActivity(permIntent);
            return;
        }

        triggerBtn.setEnabled(false);
        statusView.setText(activity.getString(R.string.updater_downloading));
        new Thread(() -> {
            File dir = new File(activity.getCacheDir(), "updates");
            //noinspection ResultOfMethodCallIgnored
            dir.mkdirs();
            File stagedApk = null;
            try {
                AndroidRollout.recheck(prefs, readInstalledVersion(activity), selection);
                stagedApk = File.createTempFile("QuietDesk-", ".apk", dir);
                httpsDownloadToFile(apkUrl, stagedApk, expectedSize, downloaded -> {
                    int pct = expectedSize > 0 ? (int) ((downloaded * 100L) / expectedSize) : 0;
                    activity.runOnUiThread(() -> {
                        if (triggerBtn.getParent() != null) {
                            statusView.setText(activity.getString(R.string.updater_progress, pct));
                        }
                    });
                });

                JSONObject verifyFileReq = new JSONObject();
                verifyFileReq.put("filePath", stagedApk.getAbsolutePath());
                verifyFileReq.put("expectedSize", expectedSize);
                verifyFileReq.put("expectedSha256", expectedSha256);
                JSONObject verifyRes = new JSONObject(NativeBridge.verifyApkFile(verifyFileReq.toString()));
                if (!verifyRes.optBoolean("ok", false)) {
                    throw new IllegalStateException(verifyRes.optString("error", activity.getString(R.string.updater_hash_failed)));
                }

                if (!isIdleForUpdate()) {
                    throw new IllegalStateException(activity.getString(R.string.updater_deferred));
                }
                PackageInfo apk = activity.getPackageManager().getPackageArchiveInfo(stagedApk.getAbsolutePath(), 0);
                if (apk == null || !activity.getPackageName().equals(apk.packageName)
                        || !selection.target().version().equals(apk.versionName)
                        || selection.target().build() != apk.getLongVersionCode()) throw AndroidRollout.changed();
                AndroidRollout.Selection approved = AndroidRollout.recheck(prefs, readInstalledVersion(activity), selection);
                commitPackageInstallerSession(activity, stagedApk, expectedSize, prefs, approved);
                activity.runOnUiThread(() -> {
                    if (triggerBtn.getParent() == null) return;
                    statusView.setText(activity.getString(R.string.updater_verified));
                    triggerBtn.setEnabled(true);
                });
            } catch (Exception e) {
                activity.runOnUiThread(() -> {
                    if (triggerBtn.getParent() == null) return;
                    statusView.setText(activity.getString(R.string.updater_download_failed, e.getMessage()));
                    statusView.setTextColor(Color.parseColor("#C92A2A"));
                    triggerBtn.setEnabled(true);
                });
            } finally {
                if (stagedApk != null) stagedApk.delete();
            }
        }).start();
    }

    private static void commitPackageInstallerSession(Context context, File verifiedApk, long exactBytes,
            SharedPreferences prefs, AndroidRollout.Selection approved) throws Exception {
        PackageInstaller installer = context.getPackageManager().getPackageInstaller();
        PackageInstaller.SessionParams params =
                new PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL);
        params.setAppPackageName(context.getPackageName());
        params.setSize(exactBytes);

        int sessionId = installer.createSession(params);
        try (PackageInstaller.Session session = installer.openSession(sessionId)) {
            try (InputStream in = new FileInputStream(verifiedApk);
                 OutputStream out = session.openWrite("QuietDesk-base.apk", 0, exactBytes)) {
                byte[] buf = new byte[64 * 1024];
                int n;
                while ((n = in.read(buf)) > 0) {
                    out.write(buf, 0, n);
                }
                session.fsync(out);
            }
            Intent callbackIntent = new Intent(context, UpdateInstallReceiver.class);
            callbackIntent.setPackage(context.getPackageName());
            int flags = PendingIntent.FLAG_UPDATE_CURRENT;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                flags |= PendingIntent.FLAG_MUTABLE;
            }
            PendingIntent pi = PendingIntent.getBroadcast(context, sessionId, callbackIntent, flags);
            synchronized (AndroidRollout.class) {
                approved.requireCurrent(prefs);
                if (!isIdleForUpdate()) throw new IllegalStateException(context.getString(R.string.updater_deferred));
                session.commit(pi.getIntentSender());
            }
        } catch (Exception e) {
            try {
                installer.abandonSession(sessionId);
            } catch (Exception ignored) {
            }
            throw e;
        }
    }

    private interface ProgressListener {
        void onProgress(long bytesRead);
    }

    static byte[] readEnvelope(HttpURLConnection conn) throws Exception {
        try (InputStream in = conn.getInputStream();
             ByteArrayOutputStream out = new ByteArrayOutputStream()) {
            byte[] buf = new byte[8192];
            int total = 0;
            int n;
            while ((n = in.read(buf)) != -1) {
                total += n;
                if (total > MAX_ENVELOPE_BYTES) {
                    throw new IllegalStateException(MobileStrings.get(R.string.updater_response_too_large));
                }
                out.write(buf, 0, n);
            }
            return out.toByteArray();
        }
    }

    private static void httpsDownloadToFile(String rawUrl, File dst, long expectedBytes, ProgressListener listener) throws Exception {
        if (expectedBytes <= 0 || expectedBytes > MAX_APK_BYTES) {
            throw new IllegalArgumentException(MobileStrings.get(R.string.updater_invalid_size));
        }
        HttpURLConnection conn = openSafeHttpsWithRedirects(rawUrl);
        try (InputStream in = conn.getInputStream();
             FileOutputStream out = new FileOutputStream(dst)) {
            byte[] buf = new byte[64 * 1024];
            long total = 0;
            int n;
            while ((n = in.read(buf)) != -1) {
                total += n;
                if (total > expectedBytes) {
                    throw new IllegalStateException(MobileStrings.get(R.string.updater_mismatched_size));
                }
                out.write(buf, 0, n);
                if (listener != null) listener.onProgress(total);
            }
            out.getFD().sync();
        } finally {
            conn.disconnect();
        }
    }

    private static HttpURLConnection openSafeHttpsWithRedirects(String startUrl) throws Exception {
        String current = startUrl;
        for (int hop = 0; hop < 6; hop++) {
            URL url = new URL(current);
            if (!"https".equalsIgnoreCase(url.getProtocol())
                    || url.getUserInfo() != null
                    || (url.getPort() != -1 && url.getPort() != 443)) {
                throw new SecurityException(MobileStrings.get(R.string.updater_insecure_url));
            }
            String host = url.getHost() == null ? "" : url.getHost().toLowerCase(Locale.US);
            boolean allowedHost = host.equals("github.com")
                    || host.endsWith(".githubusercontent.com");
            if (!allowedHost) {
                throw new SecurityException(MobileStrings.get(R.string.updater_rejected_host, host));
            }
            HttpsURLConnection conn = (HttpsURLConnection) url.openConnection();
            conn.setInstanceFollowRedirects(false);
            conn.setConnectTimeout(12_000);
            conn.setReadTimeout(25_000);
            conn.setUseCaches(false);
            int code = conn.getResponseCode();
            if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308) {
                String loc = conn.getHeaderField("Location");
                conn.disconnect();
                if (loc == null || loc.isEmpty()) {
                    throw new IllegalStateException(MobileStrings.get(R.string.updater_missing_location));
                }
                current = new URL(url, loc).toString();
                continue;
            }
            if (code < 200 || code >= 300) {
                conn.disconnect();
                throw new IllegalStateException(MobileStrings.get(R.string.updater_http_error, code));
            }
            return conn;
        }
        throw new IllegalStateException(MobileStrings.get(R.string.updater_redirect_limit));
    }

    private static boolean isIdleForUpdate() {
        if (SessionActivity.isAnySessionActive() || HostCaptureService.isSharingActive()) {
            return false;
        }
        long lastEnd = SessionActivity.lastSessionEndedElapsedMs();
        return lastEnd == 0L || (SystemClock.elapsedRealtime() - lastEnd) >= POST_SESSION_COOLDOWN_MS;
    }

    @SuppressWarnings("deprecation")
    private static String[] readInstalledVersion(Context context) {
        try {
            PackageInfo info = context.getPackageManager().getPackageInfo(context.getPackageName(), 0);
            String ver = info.versionName != null ? info.versionName : "";
            long build = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P
                    ? info.getLongVersionCode()
                    : info.versionCode;
            return new String[]{ver, String.valueOf(build)};
        } catch (PackageManager.NameNotFoundException e) {
            return new String[]{"", "0"};
        }
    }

    private static String primaryAbi() {
        String[] abis = Build.SUPPORTED_ABIS;
        if (abis != null && abis.length > 0 && abis[0] != null && !abis[0].isEmpty()) {
            return abis[0];
        }
        return "universal";
    }

    private static int dp(Context ctx, int val) {
        return Math.round(TypedValue.applyDimension(
                TypedValue.COMPLEX_UNIT_DIP, val, ctx.getResources().getDisplayMetrics()));
    }
}
