package local.quietdesk.mobile;

import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.Bundle;
import android.os.SystemClock;
import android.provider.DocumentsContract;
import android.widget.Toast;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.IOException;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;

import local.quietdesk.mobile.session.SessionMediaRoute;

public final class DiagnosticReport {
    public enum Failure { connectionFailed, interrupted }
    private enum State { connecting, connected, reconnecting, ended }

    private static final int SAVE_REQUEST = 2033;
    private static final String NAME = "QuietDesk-Diagnostics.json";
    private static DiagnosticReport latest = new DiagnosticReport();
    private final long startedAt = SystemClock.elapsedRealtime();
    private State state;
    private Failure failure;
    private SessionMediaRoute.Control controlRoute;
    private SessionMediaRoute.Media mediaRoute;
    private final ArrayDeque<JSONObject> mediaTransitions = new ArrayDeque<>();
    private final ArrayDeque<JSONObject> peerObservations = new ArrayDeque<>();
    private String routeSelectionReason;
    private Long connectedMs;
    private Long firstFrameMs;
    private Double rttMs;
    private Boolean canControl;
    private Boolean liveSettings;
    private Boolean remoteAudio;
    private Integer width;
    private Integer height;
    private String codec;

    public static DiagnosticReport begin() {
        latest = new DiagnosticReport();
        latest.state = State.connecting;
        return latest;
    }

    public void connected(boolean control, boolean settings, boolean audio) {
        state = State.connected;
        if (connectedMs == null) connectedMs = elapsed();
        canControl = control;
        liveSettings = settings;
        remoteAudio = audio;
    }

    public void frame(int width, int height, int codec) {
        if (firstFrameMs == null) firstFrameMs = elapsed();
        this.width = width;
        this.height = height;
        this.codec = switch (codec) { case 0 -> "h264"; case 1 -> "hevc"; case 2 -> "av1"; default -> null; };
    }

    public void route(SessionMediaRoute route) {
        controlRoute = route.control();
        mediaRoute = route.media();
    }

    public void selection(Context context, String reason) {
        routeSelectionReason = null;
        for (String allowed : context.getResources().getStringArray(R.array.diagnostic_route_reasons)) {
            if (allowed.equals(reason)) {
                routeSelectionReason = allowed;
                break;
            }
        }
    }

    // Only copy fields from the local numeric schema. Never retain raw events, peer labels or IDs.
    private static void numbers(JSONObject out, JSONObject in, long upper, String... keys) throws JSONException {
        for (String key : keys) {
            Object value = in.opt(key);
            if (!(value instanceof Integer || value instanceof Long)) continue;
            long count = ((Number) value).longValue();
            if (count >= 0 && count <= upper) out.put(key, count);
        }
    }

    public void mediaPath(JSONObject entry) throws JSONException {
        JSONObject out = new JSONObject().put("atMs", elapsed());
        numbers(out, entry, Integer.MAX_VALUE, "connectionID");
        numbers(out, entry, 0xffff_ffffL, "epoch");
        numbers(out, entry, 255, "phase", "path", "cause", "failure");
        numbers(out, entry, 86_400_000, "retryMs", "pongAgeMs", "videoAgeMs", "decodeAgeMs",
                "feedbackAgeMs", "repairAgeMs", "expiredAgeMs");
        if (!out.has("connectionID") || !out.has("phase") || !out.has("path")) return;
        if (mediaTransitions.size() == 12) mediaTransitions.removeFirst();
        mediaTransitions.addLast(out);
    }

    public void peer(JSONObject entry) throws JSONException {
        JSONObject out = new JSONObject().put("atMs", elapsed());
        numbers(out, entry, Integer.MAX_VALUE, "peerTrace");
        numbers(out, entry, 255, "reason");
        numbers(out, entry, 65535, "targets", "targetsIPv6", "checksSent", "checksIssued",
                "checksReceived", "directReplies", "relayReplies");
        if (!out.has("peerTrace") || !out.has("reason") || !(entry.opt("statusOnly") instanceof Boolean)) return;
        out.put("statusOnly", entry.getBoolean("statusOnly"));
        if (entry.opt("nomination") instanceof Boolean) out.put("nomination", entry.getBoolean("nomination"));
        if (peerObservations.size() == 6) peerObservations.removeFirst();
        peerObservations.addLast(out);
    }
    public void roundTrip(double milliseconds) {
        if (Double.isFinite(milliseconds) && milliseconds >= 0) rttMs = milliseconds;
    }
    public void reconnecting() {
        failure = connectedMs == null ? Failure.connectionFailed : Failure.interrupted;
        state = State.reconnecting;
        controlRoute = null;
        routeSelectionReason = null;
        mediaRoute = null;
    }
    public void end(boolean failed) {
        if (failed && failure == null) {
            failure = connectedMs == null ? Failure.connectionFailed : Failure.interrupted;
        }
        state = State.ended;
    }

    private long elapsed() { return SystemClock.elapsedRealtime() - startedAt; }

    private String json() throws JSONException {
        return new JSONObject()
                .put("schemaVersion", 1).put("platform", "android").put("environment", "unknown")
                .put("state", state == null ? null : state.name())
                .put("failure", failure == null ? null : failure.name())
                .put("controlRoute", controlRoute == null ? null : controlRoute.name())
                .put("mediaRoute", mediaRoute == null ? null : mediaRoute.name())
                .put("mediaTransitions", mediaTransitions.isEmpty() ? null : new JSONArray(mediaTransitions))
                .put("peerObservations", peerObservations.isEmpty() ? null : new JSONArray(peerObservations))
                .put("routeSelectionReason", routeSelectionReason)
                .put("connectedMilliseconds", connectedMs).put("firstFrameMilliseconds", firstFrameMs)
                .put("roundTripMilliseconds", rttMs).put("gpuUtilization", "unknown")
                .put("width", width).put("height", height).put("codec", codec)
                .put("canControl", canControl).put("liveSettings", liveSettings).put("remoteAudio", remoteAudio)
                .toString(2);
    }

    static final class Export {
        private String pending;

        void restore(Bundle saved) {
            if (saved != null) pending = saved.getString("diagnosticExportPending");
        }
        void saveState(Bundle out) { out.putString("diagnosticExportPending", pending); }

        void preview(Activity activity) {
            try {
                String report = latest.json();
                MobileUi.alert(activity).setTitle(activity.getString(R.string.settings_diagnostics))
                        .setMessage(activity.getString(R.string.diagnostics_description, report))
                        .setNegativeButton(activity.getString(R.string.cancel), null)
                        .setPositiveButton(activity.getString(R.string.diagnostics_choose), (dialog, which) -> {
                            pending = report;
                            Intent intent = new Intent(Intent.ACTION_CREATE_DOCUMENT)
                                    .addCategory(Intent.CATEGORY_OPENABLE).setType("application/json")
                                    .putExtra(Intent.EXTRA_TITLE, NAME);
                            try {
                                activity.startActivityForResult(intent, SAVE_REQUEST);
                            } catch (android.content.ActivityNotFoundException error) {
                                pending = null;
                                message(activity, activity.getString(R.string.diagnostics_picker_missing));
                            }
                        }).show();
            } catch (JSONException error) {
                message(activity, activity.getString(R.string.diagnostics_failed));
            }
        }

        boolean result(Activity activity, int request, int status, Intent result) {
            if (request != SAVE_REQUEST) return false;
            String report = pending;
            pending = null;
            if (status != Activity.RESULT_OK || result == null || result.getData() == null || report == null) return true;
            Uri target = result.getData();
            try (OutputStream stream = activity.getContentResolver().openOutputStream(target, "wt")) {
                if (stream == null) throw new IOException();
                stream.write(report.getBytes(StandardCharsets.UTF_8));
            } catch (IOException | SecurityException error) {
                boolean removed = false;
                try {
                    removed = DocumentsContract.deleteDocument(activity.getContentResolver(), target);
                } catch (IOException | RuntimeException ignored) {}
                message(activity, removed ? activity.getString(R.string.diagnostics_save_failed) : activity.getString(R.string.diagnostics_incomplete));
                return true;
            }
            MobileUi.alert(activity).setTitle(activity.getString(R.string.diagnostics_saved))
                    .setMessage(activity.getString(R.string.diagnostics_delete_hint))
                    .setNegativeButton(activity.getString(R.string.acct_close), null)
                    .setNeutralButton(activity.getString(R.string.diagnostics_delete), (dialog, which) -> {
                        try {
                            if (DocumentsContract.deleteDocument(activity.getContentResolver(), target)) {
                                message(activity, activity.getString(R.string.diagnostics_deleted));
                                return;
                            }
                        } catch (IOException | RuntimeException ignored) {}
                        message(activity, activity.getString(R.string.diagnostics_delete_failed));
                    }).show();
            return true;
        }

        private void message(Activity activity, String text) {
            Toast.makeText(activity, text, Toast.LENGTH_LONG).show();
        }
    }
}
