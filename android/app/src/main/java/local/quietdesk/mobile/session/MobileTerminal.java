package local.quietdesk.mobile.session;

import android.content.Context;
import android.os.Handler;
import android.os.Looper;

import java.util.UUID;
import java.util.function.Predicate;
import java.util.function.Supplier;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.core.NativeBridge;
import org.json.JSONException;
import org.json.JSONObject;

/** Owned by one foreground viewer. Only opaque SSH frames go to the desktop. */
final class MobileTerminal {
    private final Handler main = new Handler(Looper.getMainLooper());
    private final Supplier<String> grant;
    private final Predicate<String> transmit;
    private String desktop;
    private String id;
    private String reason = "";
    private int remaining;
    String title;
    String phase = "idle";
    String fingerprint = "";
    String screen = "";
    Runnable changed;

    MobileTerminal(Supplier<String> grant, Predicate<String> transmit) {
        this.grant = grant;
        this.transmit = transmit;
    }

    boolean running() { return id != null; }

    boolean allowed() {
        String current = grant.get();
        return current != null && !current.isEmpty() && (!running() || current.equals(desktop));
    }

    boolean open(String user) {
        if (running() || !allowed() || !user.matches("[a-zA-Z0-9_.][a-zA-Z0-9_.-]{0,63}")) return false;
        desktop = grant.get();
        id = UUID.randomUUID().toString();
        boolean opened = perform("open", user, null);
        if (opened) main.postDelayed(poll, 100);
        return opened;
    }

    void rename(String name) {
        String clean = name.trim();
        if (!running() || clean.isEmpty()) return;
        title = clean.substring(0, clean.offsetByCodePoints(0, Math.min(32, clean.codePointCount(0, clean.length()))));
        if (changed != null) changed.run();
    }

    void receive(JSONObject event) {
        if (running() && desktop.equals(event.optString("sessionID"))) perform("receive", null, event.optString("frame"));
    }

    void stop() { if (running()) perform("stop", null, null); }
    void verify() { if (phase.equals("verify")) perform("verify", fingerprint, null); }
    boolean authenticate(String password) {
        return phase.equals("password") && !password.isEmpty() && password.length() <= 1024 && perform("password", password, null);
    }
    boolean input(String line) { return phase.equals("active") && line.length() <= 2049 && perform("input", line, null); }

    private final Runnable poll = new Runnable() {
        @Override public void run() {
            if (!running()) return;
            perform("poll", null, null);
            if (running()) main.postDelayed(this, "requested".equals(phase) ? 250 : 32);
        }
    };

    private boolean perform(String op, String value, String frame) {
        if (!running()) return false;
        if (!op.equals("stop") && !allowed()) {
            stop();
            return false;
        }
        try {
            JSONObject request = new JSONObject().put("id", id).put("op", op).put("value", value).put("frame", frame);
            JSONObject reply = new JSONObject(NativeBridge.terminalCommand(request.toString()));
            if (reply.has("frame")) {
                String message = new JSONObject().put("op", "terminal").put("sessionId", desktop)
                        .put("frame", reply.getString("frame")).toString();
                if (!transmit.test(message)) {
                    if (!op.equals("stop")) stop();
                    else finish("disconnected");
                    return false;
                }
            }
            String next = reply.getString("phase");
            if ("ended".equals(next)) {
                finish(reply.optString("reason"));
                return false;
            }
            boolean refresh = !phase.equals(next) || remaining != reply.optInt("remaining") || reply.has("screen");
            phase = next;
            remaining = reply.optInt("remaining");
            fingerprint = reply.optString("fingerprint");
            if (reply.has("screen")) screen = reply.getString("screen");
            if (refresh && changed != null) changed.run();
            return reply.optBoolean("ok");
        } catch (JSONException invalid) {
            if (!op.equals("stop")) stop();
            else finish("failed");
            return false;
        }
    }

    private void finish(String why) {
        main.removeCallbacks(poll);
        id = desktop = null;
        reason = why;
        phase = "ended";
        title = null;
        screen = fingerprint = "";
        remaining = 0;
        if (changed != null) changed.run();
    }

    String title(Context context) { return title == null ? context.getString(R.string.session_terminal_default) : title; }

    String status(Context context) {
        String state = switch (phase) {
            case "requested" -> context.getString(R.string.session_terminal_requested);
            case "connecting", "connectingSSH" -> context.getString(R.string.session_terminal_connecting);
            case "verify" -> context.getString(R.string.session_terminal_verify);
            case "password" -> context.getString(R.string.session_terminal_password);
            case "authenticating" -> context.getString(R.string.session_terminal_authenticating);
            case "active" -> context.getString(R.string.session_connected);
            case "ended" -> switch (reason) {
                case "denied" -> context.getString(R.string.session_terminal_denied);
                case "revoked" -> context.getString(R.string.session_terminal_revoked);
                case "expired" -> context.getString(R.string.session_terminal_expired);
                case "authentication" -> context.getString(R.string.session_terminal_auth_failed);
                case "unavailable", "disconnected" -> context.getString(R.string.session_terminal_unavailable);
                case "closed" -> context.getString(R.string.session_terminal_ended);
                default -> context.getString(R.string.session_terminal_failed);
            };
            default -> context.getString(R.string.session_terminal_idle);
        };
        return remaining == 0 ? state : context.getString(R.string.session_terminal_remaining, state, remaining / 60, remaining % 60);
    }
}
