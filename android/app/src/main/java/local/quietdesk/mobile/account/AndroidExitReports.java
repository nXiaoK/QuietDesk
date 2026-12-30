package local.quietdesk.mobile.account;

import android.app.ActivityManager;
import android.app.Application;
import android.app.ApplicationExitInfo;
import android.content.Context;
import android.content.SharedPreferences;
import android.content.pm.PackageInfo;
import android.os.Build;
import android.os.Process;
import org.json.JSONObject;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.Base64;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;

/** Android 11+ only. Never install an exception handler, touch traces or change crash handling. */
final class AndroidExitReports {
    interface Sender { void send(JSONObject params) throws Exception; }
    private static final String MARKER = "diagnostic_exit_marker";
    private static final long MAX_AGE = TimeUnit.DAYS.toMillis(14);
    private static final int SIZE = 16;

    private final Application app;
    private final Sender sender;
    private final ThreadPoolExecutor worker = new ThreadPoolExecutor(0, 1, 10, TimeUnit.SECONDS, new LinkedBlockingQueue<>());
    private volatile String revision = "";

    AndroidExitReports(Application app, Sender sender) {
        this.app = app;
        this.sender = sender;
    }

    // Called from the main thread after applying the account kernel's authoritative state.
    void observe(JSONObject state) {
        if (Build.VERSION.SDK_INT < 30) return;
        JSONObject server = state.optJSONObject("server");
        JSONObject features = server == null ? null : server.optJSONObject("features");
        String active = state.optString("telemetryRevision");
        String next = "loggedIn".equals(state.optString("phase")) && features != null
                && Boolean.TRUE.equals(features.opt("clientIncidents")) && active.matches("[0-9a-f]{32}") ? active : "";
        if (next.equals(revision)) return;
        revision = next;
        worker.execute(() -> {
            try {
                if (next.equals(revision)) update(next);
            } catch (Exception | LinkageError ignored) {
                // The OS may throttle process summaries. Diagnostics never hold up the account or a session.
            }
        });
    }

    private void update(String current) throws Exception {
        ActivityManager manager = app.getSystemService(ActivityManager.class);
        SharedPreferences settings = app.getSharedPreferences("quietdesk_account", Context.MODE_PRIVATE);
        if (current.isEmpty()) {
            settings.edit().remove(MARKER).commit();
            if (manager != null) manager.setProcessStateSummary(new byte[0]);
            return;
        }
        if (manager == null || !app.getPackageName().equals(Application.getProcessName())) return;
        PackageInfo info = app.getPackageManager().getPackageInfo(app.getPackageName(), 0);
        String version = info.versionName;
        long build = info.getLongVersionCode();
        if (version == null || !version.matches("[0-9]{1,3}\\.[0-9]{1,4}\\.[0-9]{1,6}") || build < 0 || build > 99999999) return;
        String arch = architecture(Process.is64Bit(), System.getProperty("os.arch", ""));
        String previous = settings.getString(MARKER, "");
        byte[] tag = new byte[SIZE];
        new SecureRandom().nextBytes(tag);

        // A fresh random tag is the only data given to Android. Rotate the private receipt
        // before reading history so a crash during upload cannot replay an older record.
        String receipt = receipt(tag, current, version, build, arch);
        if (!current.equals(revision) || !settings.edit().putString(MARKER, receipt).commit()) return;
        manager.setProcessStateSummary(tag);
        if (previous == null || previous.isEmpty() || !current.equals(revision)) return;
        long now = System.currentTimeMillis();
        for (ApplicationExitInfo e : manager.getHistoricalProcessExitReasons(app.getPackageName(), 0, 8)) {
            if (!app.getPackageName().equals(e.getProcessName())) continue;
            String kind = classify(e.getReason(), e.getTimestamp(), now, e.getProcessStateSummary(),
                    previous, current, version, build, arch);
            if (kind != null && current.equals(revision)) {
                JSONObject item = new JSONObject().put("kind", kind).put("stage", "app").put("role", "app")
                        .put("reason", "unknown").put("arch", arch).put("version", version).put("build", build);
                sender.send(new JSONObject().put("revision", current).put("incident", item));
            }
            return; // Only the immediately preceding app process is in scope.
        }
    }

    static String receipt(byte[] tag, String consent, String version, long build, String arch) throws Exception {
        MessageDigest digest = MessageDigest.getInstance("SHA-256");
        digest.update(tag);
        digest.update((consent + "/" + version + "/" + build + "/" + arch).getBytes(StandardCharsets.US_ASCII));
        return Base64.getEncoder().encodeToString(digest.digest());
    }

    static String classify(int reason, long when, long now, byte[] tag, String previous, String consent,
                           String version, long build, String arch) throws Exception {
        if (tag == null || tag.length != SIZE || previous.isEmpty() || !consent.matches("[0-9a-f]{32}")
                || when <= 0 || when > now || now - when >= MAX_AGE
                || !receipt(tag, consent, version, build, arch).equals(previous)) return null;
        return switch (reason) {
            case ApplicationExitInfo.REASON_CRASH -> "uncaughtException";
            case ApplicationExitInfo.REASON_CRASH_NATIVE -> "nativeCrash";
            case ApplicationExitInfo.REASON_ANR -> "notResponding";
            default -> null;
        };
    }

    static String architecture(boolean wide, String cpu) {
        if (cpu.startsWith("arm") || cpu.equals("aarch64")) return wide ? "arm64" : "arm";
        if (cpu.startsWith("x86") || cpu.equals("amd64") || cpu.equals("i686")) return wide ? "x64" : "x86";
        return "unknown";
    }
}
