package local.quietdesk.mobile.account;

import org.json.JSONObject;
import static local.quietdesk.mobile.account.AccountActivity.data;
import static local.quietdesk.mobile.account.AccountActivity.object;

/** A consent prompt is valid only for the login and local preference that opened it. */
record TelemetryPreference(Kind kind, String server, String owner, String device, long epoch, String revision) {
    enum Kind {
        INCIDENTS("故障统计", "telemetryRevision", "clientIncidents", "account.telemetry.set"),
        CONNECTIONS("连接诊断", "connectionReportRevision", "connectionReports", "account.connectionReports.set");

        final String title, revisionKey, feature, operation;
        Kind(String title, String revisionKey, String feature, String operation) {
            this.title = title;
            this.revisionKey = revisionKey;
            this.feature = feature;
            this.operation = operation;
        }
    }

    static TelemetryPreference from(JSONObject snapshot, Kind kind) {
        JSONObject server = object(snapshot, "server");
        return checked(kind, snapshot.optString("phase"), server.optString("url"),
                object(snapshot, "account").optString("id"), object(snapshot, "device").optString("uuid"),
                snapshot.optLong("directoryEpoch", -1), snapshot.optString(kind.revisionKey),
                Boolean.TRUE.equals(object(server, "features").opt(kind.feature)));
    }

    static TelemetryPreference checked(Kind kind, String phase, String server, String owner, String device, long epoch,
                                       String revision, boolean supported) {
        if (!"loggedIn".equals(phase) || server.isEmpty() || owner.isEmpty() || device.isEmpty() || epoch < 0
                || (revision.isEmpty() ? !supported : !revision.matches("[0-9a-f]{32}"))) return null;
        return new TelemetryPreference(kind, server, owner, device, epoch, revision);
    }

    boolean enabled() { return !revision.isEmpty(); }

    boolean canChange(TelemetryPreference current, boolean remoteControl) {
        return equals(current) && (enabled() || !remoteControl);
    }

    JSONObject change() {
        return data("server", server, "accountID", owner, "deviceUUID", device, "revision", revision, "enabled", !enabled());
    }

    boolean acknowledged(String value) {
        return enabled() ? value.isEmpty() : value.matches("[0-9a-f]{32}");
    }
}
