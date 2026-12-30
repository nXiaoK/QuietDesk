package local.quietdesk.mobile.account;

import android.app.ApplicationExitInfo;

public final class AndroidTelemetryChecks {
    private static final String REVISION = "a".repeat(32);

    private static TelemetryPreference choice(String server, String owner, String device, long epoch,
                                              String revision, boolean supported) {
        return TelemetryPreference.checked(TelemetryPreference.Kind.INCIDENTS, "loggedIn", server, owner, device, epoch, revision, supported);
    }

    public static void main(String[] args) throws Exception {
        var off = choice("server", "owner", "device", 5, "", true);
        var on = choice("server", "owner", "device", 5, REVISION, true);
        var reports = TelemetryPreference.checked(TelemetryPreference.Kind.CONNECTIONS, "loggedIn", "server", "owner", "device", 5, "", true);
        if (reports == null || reports.enabled() || !reports.canChange(reports, false)
                || reports.canChange(off, false) || reports.canChange(reports, true)
                || !reports.kind().operation.equals("account.connectionReports.set")
                || TelemetryPreference.checked(TelemetryPreference.Kind.CONNECTIONS, "loggedIn", "server", "owner", "device", 5, "", false) != null) {
            throw new AssertionError("independent connection report consent and old servers");
        }
        if (off.enabled() || !on.enabled() || !off.canChange(off, false) || off.canChange(off, true)
                || !on.canChange(on, true) || off.canChange(null, false) || off.canChange(on, false)) {
            throw new AssertionError("only grant from a local review, always allow revocation");
        }
        if (off.canChange(choice("other", "owner", "device", 5, "", true), false)
                || off.canChange(choice("server", "other", "device", 5, "", true), false)
                || off.canChange(choice("server", "owner", "other", 5, "", true), false)
                || off.canChange(choice("server", "owner", "device", 6, "", true), false)) {
            throw new AssertionError("stale approval");
        }
        if (choice("server", "owner", "device", 5, "", false) != null
                || choice("server", "owner", "device", 5, "invalid", true) != null
                || !on.equals(choice("server", "owner", "device", 5, REVISION, false))
                || TelemetryPreference.checked(TelemetryPreference.Kind.INCIDENTS, "loggedOut", "server", "owner", "device", 5, REVISION, true) != null
                || !on.acknowledged("") || on.acknowledged(REVISION) || !off.acknowledged(REVISION)
                || off.acknowledged("") || off.acknowledged("unexpected")) {
            throw new AssertionError("consent scope or receipt");
        }
        System.out.println("PASS Android telemetry scope, local confirmation, withdrawal and receipt checks");
        byte[] tag = new byte[16];
        String previous = AndroidExitReports.receipt(tag, REVISION, "1.2.3", 7, "arm64");
        int crash = ApplicationExitInfo.REASON_CRASH;
        long now = 1_800_000_000_000L;
        int[] reasons = {crash, ApplicationExitInfo.REASON_CRASH_NATIVE, ApplicationExitInfo.REASON_ANR,
                ApplicationExitInfo.REASON_LOW_MEMORY, ApplicationExitInfo.REASON_USER_REQUESTED,
                ApplicationExitInfo.REASON_EXIT_SELF, ApplicationExitInfo.REASON_SIGNALED, -100};
        String[] kinds = {"uncaughtException", "nativeCrash", "notResponding", null, null, null, null, null};
        for (int i = 0; i < reasons.length; i++) {
            String category = AndroidExitReports.classify(reasons[i], now - 1, now, tag, previous, REVISION, "1.2.3", 7, "arm64");
            if (!java.util.Objects.equals(category, kinds[i])) throw new AssertionError("exit reason " + reasons[i]);
        }
        for (String consent : new String[]{"", "b".repeat(32), "broken"}) {
            if (AndroidExitReports.classify(crash, now - 1, now, tag, previous, consent, "1.2.3", 7, "arm64") != null)
                throw new AssertionError("replaced consent");
        }
        for (long time : new long[]{-100, 0, now + 1, now - 14 * 86400000L}) {
            if (AndroidExitReports.classify(crash, time, now, tag, previous, REVISION, "1.2.3", 7, "arm64") != null)
                throw new AssertionError("stale or future record");
        }
        if (AndroidExitReports.classify(crash, now, now, tag, "", REVISION, "1.2.3", 7, "arm64") != null
                || AndroidExitReports.classify(crash, now, now, tag, previous, REVISION, "2.0.0", 7, "arm64") != null
                || AndroidExitReports.classify(crash, now, now, tag, previous, REVISION, "1.2.3", 8, "arm64") != null
                || AndroidExitReports.classify(crash, now, now, tag, previous, REVISION, "1.2.3", 7, "x64") != null)
            throw new AssertionError("upgraded or different process");
        tag[0]++;
        for (byte[] other : new byte[][]{null, new byte[15], tag}) {
            if (AndroidExitReports.classify(crash, now, now, other, previous, REVISION, "1.2.3", 7, "arm64") != null)
                throw new AssertionError("missing or already consumed marker");
        }
        if (!"arm64".equals(AndroidExitReports.architecture(true, "aarch64"))
                || !"arm".equals(AndroidExitReports.architecture(false, "armv7l"))
                || !"x64".equals(AndroidExitReports.architecture(true, "x86_64"))
                || !"unknown".equals(AndroidExitReports.architecture(true, "other"))) throw new AssertionError("arch");
        System.out.println("PASS Android previous exit classification, age, release, one-use marker and consent boundaries");
    }
}
