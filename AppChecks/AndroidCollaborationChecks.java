package local.quietdesk.mobile.session;

import android.app.Activity;
import local.quietdesk.mobile.DiagnosticReport;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.account.DeviceRoute;
import local.quietdesk.mobile.files.TransferHistory;
import android.app.Instrumentation;
import android.content.Context;
import android.os.Build;
import android.os.Bundle;
import android.os.SystemClock;
import android.view.InputDevice;
import android.view.MotionEvent;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.widget.FrameLayout;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.atomic.AtomicReference;
import org.json.JSONException;
import org.json.JSONObject;

public final class AndroidCollaborationChecks extends Instrumentation {
    private final ArrayList<JSONObject> commands = new ArrayList<>();
    private CollaborationSurface surface;
    private TouchInputController controller;
    private boolean inject;
    private long time;
    private final UUID session = UUID.fromString("14ee94de-9d57-4c4c-a429-19d8b9f21d5e");

    @Override public void onCreate(Bundle args) {
        super.onCreate(args);
        start();
    }

    @Override public void onStart() {
        Bundle result = new Bundle();
        try {
            onMain(this::setup);
            onMain(this::viewOnly);
            onMain(this::replaceDisplay);
            onMain(this::pen);
            awaitContacts(1, 2);
            onMain(this::penExit);
            onMain(this::multitouch);
            awaitContacts(2, 4);
            onMain(this::checkMultitouch);
            onMain(this::quickContacts);
            awaitContacts(2, 8);
            onMain(this::checkQuickContacts);
            onMain(this::edgeContacts);
            awaitContacts(2, 12);
            onMain(this::checkEdgeContacts);
            awaitContacts(2, 13);
            onMain(this::releaseEdgeContact);
            awaitContacts(2, 4);
            onMain(this::checkEdgePair);
            onMain(this::inputRoutes);
            onMain(this::keyboardPages);
            onMain(this::modeSelector);
            onMain(this::systemGestures);
            onMain(this::quickActions);
            onMain(this::operationsSheet);
            onMain(this::sessionValues);
            onMain(this::virtualMouse);
            onMain(this::virtualCursor);
            onMain(this::pointerButtons);
            onMain(this::deviceRoutes);
            onMain(this::mediaRoutes);
            onMain(this::fileTasks);
            onMain(this::connectionCover);
            onMain(this::sessionNotices);
            onMain(this::compactWindow);
            onMain(this::terminal);
            result.putString("stream", "\nPASS Android MotionEvent collaboration checks and RWP78 input routes\n");
            finish(Activity.RESULT_OK, result);
        } catch (Throwable error) {
            result.putString("stream", "\nFAIL " + error + "\n");
            finish(Activity.RESULT_CANCELED, result);
        }
    }

    private void onMain(Runnable action) {
        AtomicReference<Throwable> failure = new AtomicReference<>();
        runOnMainSync(() -> {
            try { action.run(); } catch (Throwable error) { failure.set(error); }
        });
        if (failure.get() != null) throw new AssertionError(failure.get());
    }

    // Contact boundaries are queued on the UI thread, one per tick. A busy emulator can
    // take several frames to drain the queue. Keep the exact count and ordering checks below.
    private void awaitContacts(int lane, int expected) {
        long deadline = SystemClock.uptimeMillis() + 2000;
        int[] count = {0};
        do {
            onMain(() -> count[0] = (int) updates().stream().filter(update -> update.optInt("lane") == lane).count());
            if (count[0] >= expected) return;
            SystemClock.sleep(10);
        } while (SystemClock.uptimeMillis() < deadline);
        throw new AssertionError("lane " + lane + " timed out after " + count[0] + " of " + expected + " updates");
    }

    private void terminal() {
        AtomicReference<String> grant = new AtomicReference<>();
        ArrayList<JSONObject> frames = new ArrayList<>();
        MobileTerminal terminal = new MobileTerminal(grant::get, outgoing -> {
            JSONObject cmd = json(outgoing);
            require("terminal".equals(cmd.optString("op")) && session.toString().equals(cmd.optString("sessionId")),
                    "terminal lost desktop binding");
            byte[] bytes = android.util.Base64.decode(cmd.optString("frame"), android.util.Base64.NO_WRAP);
            require(bytes.length <= 4096, "oversized terminal control frame");
            frames.add(json(new String(bytes, java.nio.charset.StandardCharsets.UTF_8)));
            return true;
        });
        require(!terminal.open("fixture"), "terminal opened before lease rights");
        grant.set(session.toString());
        require(!terminal.open("-bad") && terminal.open("fixture"), "terminal short name validation");
        require(frames.size() == 1 && frames.get(0).optJSONObject("operation").has("request"),
                "approval request missing");
        String first = frames.get(0).optString("id");
        require(!terminal.authenticate("unused") && !terminal.input("text\r"), "terminal sent early input");
        terminal.rename("  合成测试  ");
        require("合成测试".equals(terminal.title), "terminal rename");
        terminal.receive(terminalEvent("old-desktop", first, "\"approve\":{\"_0\":5}"));
        require("requested".equals(terminal.phase), "approval crossed desktop");
        terminal.receive(terminalEvent(session.toString(), first, "\"approve\":{\"_0\":5}"));
        require("connecting".equals(terminal.phase) && frames.get(1).optJSONObject("operation").has("connect"),
                "approval did not connect");
        terminal.receive(terminalEvent(session.toString(), first, "\"end\":{\"_0\":\"revoked\"}"));
        require(!terminal.running() && terminal.screen.isEmpty() && frames.size() == 2, "revoked session retained");
        require(terminal.open("fixture"), "fresh terminal request");
        terminal.receive(terminalEvent(session.toString(), first, "\"approve\":{\"_0\":15}"));
        require("requested".equals(terminal.phase) && !first.equals(frames.get(2).optString("id")),
                "retired approval reopened terminal");
        grant.set(null);
        require(!terminal.allowed(), "terminal retained revoked permission");
        terminal.stop();
        require(!terminal.running() && frames.get(3).optJSONObject("operation").has("end"), "missing end");
    }

    private static JSONObject terminalEvent(String desktop, String id, String operation) {
        String frame = "{\"id\":\"" + id + "\",\"operation\":{" + operation + "}}";
        String encoded = android.util.Base64.encodeToString(frame.getBytes(java.nio.charset.StandardCharsets.UTF_8),
                android.util.Base64.NO_WRAP);
        return json("{\"sessionID\":\"" + desktop + "\",\"frame\":\"" + encoded + "\"}");
    }

    private void compactWindow() {
        require(SystemPicture.ratio(1, 1000).floatValue() >= .5f &&
                SystemPicture.ratio(99999, 0).floatValue() <= 2.2f, "platform picture bounds");
        for (int[] size : new int[][]{{320, 720}, {720, 320}, {180, 110}, {2112, 1080}}) {
            for (float width : new float[]{30, 250, 4000}) {
                var rect = SessionWindow.bounds(size[0], size[1], 2f, width, 1.6f, 1, .86f, -9999, 9999);
                require(new android.graphics.Rect(0, 0, size[0], size[1]).contains(rect), "window escaped viewport");
            }
        }
        Context context = getTargetContext();
        FrameLayout surface = new FrameLayout(context);
        SessionWindow window = new SessionWindow(context, surface, () -> {}, () -> {}, () -> {});
        window.measure(android.view.View.MeasureSpec.makeMeasureSpec(780, android.view.View.MeasureSpec.EXACTLY),
                android.view.View.MeasureSpec.makeMeasureSpec(1280, android.view.View.MeasureSpec.EXACTLY));
        window.layout(0, 0, 780, 1280);
        window.showSmall(true, false);
        require(window.blocksInput() && surface.getParent() == window, "small window lost original stage");
        window.showSmall(false, false);
        require(!window.blocksInput() && surface.getParent() == window, "restoring replaced the stage");
    }

    private void sessionNotices() {
        var queue = new SessionNotices.Queue();
        var network = new SessionNotices.Notice(SessionNotices.Kind.CELLULAR, "mobile", 0, 3500);
        var privacy = new SessionNotices.Notice(SessionNotices.Kind.PRIVACY, "confirmed", 0, 7000);
        queue.offer(network);
        queue.offer(privacy);
        queue.offer(privacy);
        queue.finish(network);
        require(queue.first() == privacy, "old timeout dismissed the privacy confirmation");
        queue.finish(privacy);
        require(queue.first() == network, "network notice lost or duplicate confirmation");
        queue.remove(SessionNotices.Kind.CELLULAR);
        require(queue.first() == null, "outdated mobile network notice");
        SessionNotices banner = new SessionNotices(getTargetContext());
        banner.state(false, false, false, true);
        require(banner.getVisibility() == android.view.View.GONE, "notice over handshake");
        banner.state(true, false, false, true);
        require(banner.getVisibility() == android.view.View.VISIBLE, "network notice suppressed");
        banner.state(true, false, false, false);
        require(banner.getVisibility() == android.view.View.GONE, "notice visible on Wi-Fi");
    }

    private void connectionCover() {
        int[] cancellations = {0};
        ConnectionProgressView cover = new ConnectionProgressView(getTargetContext(), () -> cancellations[0]++);
        int width = android.view.View.MeasureSpec.makeMeasureSpec(840, android.view.View.MeasureSpec.EXACTLY);
        int height = android.view.View.MeasureSpec.makeMeasureSpec(470, android.view.View.MeasureSpec.EXACTLY);
        cover.measure(width, height);
        cover.layout(0, 0, 840, 470);
        android.view.View cancel = cover.getChildAt(1);
        int y = cancel.getTop();
        for (int message : new int[] {R.string.wait_picture, R.string.remote_apps_loading}) {
            cover.setVisibility(android.view.View.GONE);
            cover.show(message);
            cover.measure(width, height);
            cover.layout(0, 0, 840, 470);
            ArrayList<android.view.View> labels = new ArrayList<>();
            cover.findViewsWithText(labels, getTargetContext().getString(message), android.view.View.FIND_VIEWS_WITH_TEXT);
            require(cover.getVisibility() == android.view.View.VISIBLE && labels.size() == 1, "wrong connection message");
            require(cover.isClickable() && cancel.getTop() == y && y > 0 && cancel.getBottom() <= 470, "moving cancel target");
            int before = cancellations[0];
            require(cancel.performClick() && cancellations[0] == before + 1, "first-frame cancellation failed");
        }
    }

    private void fileTasks() {
        TransferHistory records = new TransferHistory();
        require(records.items().isEmpty(), "empty chooser created a transfer");
        long sending = records.begin("fixture", true, -1);
        require(records.active().total() == -1, "unknown size was estimated");
        records.progress(sending, null, 60, 60, "发送");
        require(records.active() != null, "100% without remote commit");
        records.sent(sending, 60);
        records.stop(sending, "刷新失败");
        require(records.items().get(0).group() == TransferHistory.Group.SENT, "commit lost on refresh failure");
        long saving = records.begin("download", false, 1);
        records.progress(saving, null, 1, 1, "待保存");
        records.sent(saving, 1);
        require(records.active() != null, "downloaded before local save");
        records.stop(saving, "取消");
        records.saved(saving, 1);
        require(records.items().get(0).group() == TransferHistory.Group.INCOMPLETE, "late save revived a cancelled task");
        for (int i = 0; i < 101; i++) {
            long id = records.begin("zero", false, 0);
            records.progress(saving, "stale", 1, 1, "过期");
            records.saved(id, 0);
        }
        require(records.items().size() == 100 && records.items().get(0).name().equals("zero")
                && records.items().get(0).group() == TransferHistory.Group.RECEIVED, "file history boundary");
    }

    private void mediaRoutes() {
        var language = new android.content.res.Configuration();
        language.setLocale(java.util.Locale.ENGLISH);
        Context english = getTargetContext().createConfigurationContext(language);
        SessionMediaRoute local = new SessionMediaRoute(english);
        local.manual("direct", false);
        local.legacyFrame();
        require(local.label(false).equals("Direct · TCP compatibility mode"), "session route uses app language");
        local.account("relay", "工作室 · 100%");
        require(local.label(true).equals("工作室 · 100%"), "custom relay names are not format strings");
        local.account("relay", "");
        require(local.label(true).equals("Platform relay"), "missing relay name uses the translated fallback");
        language.setLocale(java.util.Locale.SIMPLIFIED_CHINESE);
        SessionMediaRoute route = new SessionMediaRoute(getTargetContext().createConfigurationContext(language));
        route.account("relay", "平台中继");
        route.peer("directHost");
        require(route.media() == SessionMediaRoute.Media.negotiating && !route.label(false).contains("P2P"), "peer alone is not video");
        require(route.observe(2, 2) && route.label(false).equals("平台中继 · TCP"), "committed TCP on account relay");
        for (int phase : new int[] {1, 3, 4, 5, 6, 7}) {
            require(!route.observe(phase, 1) && route.label(false).equals("平台中继 · TCP"), "probe changed video");
        }
        require(route.observe(2, 1) && route.media() == SessionMediaRoute.Media.punchedUDP, "direct UDP commit");
        require(!route.label(false).contains("局域网"), "an IPv6 host candidate may be public");
        route.peer("checking");
        require(route.label(false).startsWith("平台中继 · UDP") && route.media() == SessionMediaRoute.Media.relayUDP, "account label lost");
        route.peer("directSrflx");
        require(route.media() == SessionMediaRoute.Media.punchedUDP && route.label(true).equals("平台中继"), "app-only route");
        route.reset();
        route.manual("relayProxy", false);
        route.legacyFrame();
        require(route.media() == SessionMediaRoute.Media.relayCompatibleTCP && route.label(false).contains("出站代理"), "legacy video");
        route.reset();
        route.manual("headscaleDerp", true);
        route.peer("directPrflx");
        route.observe(2, 1);
        require(route.media() == SessionMediaRoute.Media.tailnetUDP && route.label(false).contains("DERP"), "tailnet transport");
        route.reset();
        route.manual("direct", false);
        route.observe(2, 3);
        require(route.media() == SessionMediaRoute.Media.directCompatibleTCP, "direct shared TCP");
        try {
            DiagnosticReport report = DiagnosticReport.begin();
            report.route(route);
            report.selection("synthetic-secret");
            for (int i = 1; i <= 15; ++i) {
                JSONObject event = new JSONObject().put("connectionID", i).put("phase", 2).put("path", 3)
                        .put("peerTrace", i).put("reason", 7).put("statusOnly", false)
                        .put("endpoint", "synthetic-secret").put("targets", -1).put("cause", "17")
                        .put("sessionID", "synthetic-secret").put("retryMs", Long.MAX_VALUE);
                report.mediaPath(event);
                report.peer(event);
            }
            var json = DiagnosticReport.class.getDeclaredMethod("json");
            json.setAccessible(true);
            JSONObject output = new JSONObject((String) json.invoke(report));
            require(output.getString("mediaRoute").equals("directCompatibleTCP"), "export is out of sync");
            require(output.getJSONArray("mediaTransitions").length() == 12
                    && output.getJSONArray("mediaTransitions").getJSONObject(0).getInt("connectionID") == 4, "media bound");
            require(output.getJSONArray("peerObservations").length() == 6
                    && output.getJSONArray("peerObservations").getJSONObject(0).getInt("peerTrace") == 10, "peer bound");
            for (String field : new String[]{"synthetic-secret", "targets", "retryMs", "cause", "sessionID", "endpoint"}) {
                require(!output.toString().contains(field), "untrusted diagnostic field " + field);
            }
        } catch (Exception error) { throw new AssertionError(error); }
    }

    private void deviceRoutes() {
        JSONObject state = json("""
                {"phase":"loggedIn","server":{"url":"https://test.invalid"},"account":{"id":"synthetic"},
                 "device":{"uuid":"local"},"directoryEpoch":3,
                 "devices":[{"uuid":"remote","nid":123456789,"online":true,"status":"connectable"}]}
                """);
        JSONObject live = state.optJSONArray("devices").optJSONObject(0);
        DeviceRoute route = DeviceRoute.read(DeviceRoute.of(state, live).put(new android.content.Intent()));
        require(DeviceRoute.available(route.resolve(state)), "current peer unavailable");
        require(!DeviceRoute.available(json("{\"online\":true,\"status\":\"viewerOnly\"}")), "controller accepted as a host");
        require(!DeviceRoute.available(json("{\"online\":false,\"status\":\"connectable\"}")), "offline device connected");
        try {
            state.put("revoked", new org.json.JSONArray().put("remote"));
            require(route.resolve(state) == null, "revoked detail reused");
            state.remove("revoked");
            state.put("directoryEpoch", 4);
            require(route.resolve(state) == null, "stale directory reused");
            state.put("directoryEpoch", 3);
            live.put("uuid", "other");
            require(route.resolve(state) == null, "numeric ID was reused for another device");
        } catch (JSONException error) { throw new AssertionError(error); }
    }

    private void pointerButtons() {
        android.content.res.Configuration portrait = new android.content.res.Configuration();
        portrait.orientation = android.content.res.Configuration.ORIENTATION_PORTRAIT;
        Context context = getTargetContext().createConfigurationContext(portrait);
        ArrayList<String> events = new ArrayList<>();
        PointerControlsView pad = new PointerControlsView(context, new PointerControlsView.ButtonActions() {
            public void clickMouseButton(int button) { events.add("click"); }
            public void setMouseButtonDown(int button, boolean down) { events.add(button + (down ? "+" : "-")); }
            public void moveHeldButton(float x, float y) { events.add(x < 0 ? "left" : "right"); }
        }, lines -> events.add("scroll"), () -> events.add("expand"));
        pad.setMode(true, true);
        require(pad.getChildAt(3).getVisibility() == android.view.View.VISIBLE &&
                pad.getChildAt(4).getVisibility() == android.view.View.GONE, "only the launcher in touch mode");
        int height = SessionWidgets.dp(context, 800), picture = SessionWidgets.dp(context, 230);
        pad.setPictureHeight(picture);
        pad.measure(android.view.View.MeasureSpec.makeMeasureSpec(SessionWidgets.dp(context, 410), android.view.View.MeasureSpec.EXACTLY),
                android.view.View.MeasureSpec.makeMeasureSpec(height, android.view.View.MeasureSpec.EXACTLY));
        pad.layout(0, 0, pad.getMeasuredWidth(), height);
        int bottom = (height + picture) / 2;
        require(pad.getChildAt(3).getY() > bottom && pad.getChildAt(4).getTranslationY() > 0,
                "portrait launcher and wheel use the space below a wide desktop");
        pad.setPictureHeight(height * 2);
        require(pad.getChildAt(3).getTranslationY() == 0 && pad.getChildAt(4).getTranslationY() == 0,
                "zooming beyond the stage restores the normal control positions");
        pad.setMode(false, true);
        android.view.View right = pad.getChildAt(1);
        mouseSample(right, MotionEvent.ACTION_DOWN, 24, 24);
        require(right.isPressed(), "right button immediately darkens");
        mouseSample(right, MotionEvent.ACTION_MOVE, 92, 24);
        mouseSample(right, MotionEvent.ACTION_MOVE, -18, 24);
        mouseSample(right, MotionEvent.ACTION_CANCEL, -18, 24);
        mouseSample(right, MotionEvent.ACTION_UP, 20, 24);
        require(!right.isPressed() && events.equals(List.of("1+", "right", "left", "1-")), "paired drag without an extra click");
        right.performClick();
        require(events.size() == 5 && events.get(4).equals("click"), "accessibility click remains available");
    }

    private void virtualMouse() {
        Context context = getTargetContext();
        var clicks = new TouchInputController.MouseClicks();
        require(clicks.press(0, 607, 865, 0) == 1 && clicks.press(0, 607, 866, 120) == 2
                && clicks.press(0, 608, 866, 240) == 3, "consecutive clicks at one remote target");
        require(clicks.press(1, 608, 866, 280) == 1 && clicks.press(1, 630, 866, 320) == 1
                && clicks.press(1, 630, 866, 3000) == 1, "different button, location and time");
        clicks.reset();
        require(clicks.press(1, 630, 866, 3030) == 1, "cancellation ends click sequence");
        ArrayList<String> events = new ArrayList<>();
        FrameLayout parent = new FrameLayout(context);
        parent.layout(0, 0, 1400, 1100);
        VirtualMouseView mouse = new VirtualMouseView(context, new VirtualMouseView.Actions() {
            public boolean move(float x, float y, boolean dragging) { events.add(dragging ? "drag" : "move"); return true; }
            public void button(int button, boolean down) { events.add(button + (down ? "+" : "-")); }
            public void resetClicks() { clicks.reset(); }
            public void wheel(int x, int y) { events.add(x + "," + y); }
            public void handle(boolean active) { events.add(active ? "handle" : "restore"); }
            public void close() { events.add("close"); }
        });
        parent.addView(mouse);
        mouse.layout(0, 0, SessionWidgets.dp(context, 154), SessionWidgets.dp(context, 170));
        var nodes = mouse.getAccessibilityNodeProvider();
        require(nodes.createAccessibilityNodeInfo(1).getContentDescription().equals(context.getString(
                        R.string.session_virtual_button, context.getString(R.string.session_mouse_left)))
                && nodes.createAccessibilityNodeInfo(6).getContentDescription().equals(context.getString(R.string.session_mouse_close)),
                "virtual mouse buttons use localized labels");
        mouse.positionPointer();
        mouse.project(new float[] {420, 314});
        mouse.layout(0, 0, SessionWidgets.dp(context, 154), SessionWidgets.dp(context, 170));
        mouse.project(new float[] {330, 215});
        require(events.equals(List.of("move")), "rotation projects locally without moving the remote pointer");
        events.clear();
        mouseSample(mouse, MotionEvent.ACTION_DOWN, 22, 90);
        mouseSample(mouse, MotionEvent.ACTION_MOVE, 25, 92);
        mouseSample(mouse, MotionEvent.ACTION_UP, 22, 90);
        require(events.equals(List.of("0+", "0-")), "finger jitter did not drag the left button");
        events.clear();
        mouseSample(mouse, MotionEvent.ACTION_DOWN, 55, 116);
        mouseSample(mouse, MotionEvent.ACTION_UP, 55, 116);
        require(events.equals(List.of("handle", "2+", "2-", "restore")), "tap sends exactly one middle click");
        events.clear();
        mouseSample(mouse, MotionEvent.ACTION_DOWN, 55, 116);
        mouseSample(mouse, MotionEvent.ACTION_MOVE, 89, 160);
        mouseSample(mouse, MotionEvent.ACTION_UP, 89, 160);
        require(events.equals(List.of("handle", "move", "restore")), "moving the handle sends no button");
        events.clear();
        mouseSample(mouse, MotionEvent.ACTION_DOWN, 55, 63);
        mouseSample(mouse, MotionEvent.ACTION_UP, 55, 63);
        mouseSample(mouse, MotionEvent.ACTION_DOWN, 55, 72);
        mouseSample(mouse, MotionEvent.ACTION_MOVE, 57, 70);
        mouseSample(mouse, MotionEvent.ACTION_MOVE, 160, 80);
        mouseSample(mouse, MotionEvent.ACTION_MOVE, -100, 80);
        mouseSample(mouse, MotionEvent.ACTION_MOVE, 55, 72);
        mouseSample(mouse, MotionEvent.ACTION_MOVE, 55, 48);
        mouseSample(mouse, MotionEvent.ACTION_MOVE, 55, 96);
        mouseSample(mouse, MotionEvent.ACTION_CANCEL, 55, 96);
        mouseSample(mouse, MotionEvent.ACTION_UP, 55, 72);
        require(events.equals(List.of("0,3", "-5,0", "5,0", "0,3", "0,-3")), "wheel tap, clamp, dead zone, reversal and cancel");
        events.clear();
        mouseSample(mouse, MotionEvent.ACTION_DOWN, 92, 94);
        mouseSample(mouse, MotionEvent.ACTION_MOVE, 1200, 1400);
        mouseSample(mouse, MotionEvent.ACTION_CANCEL, 1200, 1400);
        mouse.cancel();
        require(events.equals(List.of("1+", "drag", "1-")), "cancel releases exactly one right drag");
        mouse.project(new float[]{1400, 1100});
        require(mouse.getX() >= 0 && mouse.getX() + mouse.getWidth() <= parent.getWidth() &&
                mouse.getY() + mouse.getHeight() <= parent.getHeight(), "shell remains reachable at bottom right");
        mouseSample(mouse, MotionEvent.ACTION_DOWN, 132, 64);
        require(events.get(events.size() - 1).equals("close"), "close target outside the right button");
        float pressure = VirtualMouseGeometry.pressure(0, 8, 300, 300);
        require(VirtualMouseGeometry.speed(4, 1) == 0 && VirtualMouseGeometry.speed(pressure, 1) > 0
                && VirtualMouseGeometry.pressure(pressure, -1, 300, 300) == 0, "edge requires a push and reverses immediately");
    }

    private void virtualCursor() {
        Context context = getTargetContext();
        CursorOverlayView cursor = new CursorOverlayView(context);
        cursor.layout(0, 0, 600, 600);
        cursor.setCursorPosition(.5, .5);
        var pixels = android.graphics.Bitmap.createBitmap(12, 24, android.graphics.Bitmap.Config.ARGB_8888);
        pixels.eraseColor(android.graphics.Color.RED);
        var png = new java.io.ByteArrayOutputStream();
        pixels.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, png);
        var target = android.graphics.Bitmap.createBitmap(600, 600, android.graphics.Bitmap.Config.ARGB_8888);
        for (int height : new int[]{12, 36, 180}) {
            cursor.updateShape(png.toByteArray(), height / 2., height, height / 4., height * .75);
            for (float zoom : new float[]{1, 2, 5}) {
                cursor.setVirtualZoom(zoom);
                target.eraseColor(0);
                var canvas = new android.graphics.Canvas(target);
                canvas.scale(zoom, zoom, 300, 300);
                cursor.draw(canvas);
                int size = SessionWidgets.dp(context, Math.min(42, Math.max(28, height)));
                require(target.getPixel(300, 300 - size / 2) == android.graphics.Color.RED
                        && target.getPixel(300, 300 - size * 3 / 4 - 2) != android.graphics.Color.RED
                        && target.getPixel(300, 300 + size / 4 + 2) != android.graphics.Color.RED
                        && target.getPixel(300 + size / 4 - 2, 300) == android.graphics.Color.RED,
                        "cursor size and asymmetric hotspot at zoom " + zoom);
            }
        }
        cursor.updateShape(png.toByteArray(), 10, 20, 21, 0);
        target.eraseColor(0);
        cursor.draw(new android.graphics.Canvas(target));
        require(target.getPixel(300, 300) != android.graphics.Color.RED, "invalid hotspot uses the fallback arrow");
    }

    private void mouseSample(android.view.View view, int action, float x, float y) {
        long now = SystemClock.uptimeMillis();
        float scale = view.getResources().getDisplayMetrics().density;
        MotionEvent event = MotionEvent.obtain(now, now, action, x * scale, y * scale, 0);
        try { view.dispatchTouchEvent(event); } finally { event.recycle(); }
    }

    private void systemGestures() {
        var edges = android.graphics.Insets.of(78, 74, 78, 84);
        require(TouchInputController.systemSwipe(edges, 2400, 1080, 510, 1075, -3, -62)
                        && TouchInputController.systemSwipe(edges, 2400, 1080, 12, 612, 80, 7)
                        && TouchInputController.systemSwipe(edges, 2400, 1080, 2398, 560, -81, 6)
                        && TouchInputController.systemSwipe(edges, 2400, 1080, 660, 15, 2, 67),
                "swiping in from the system gesture areas stays local");
        require(!TouchInputController.systemSwipe(edges, 2400, 1080, 133, 500, 62, 0)
                        && !TouchInputController.systemSwipe(edges, 2400, 1080, 2220, 500, -62, 0)
                        && !TouchInputController.systemSwipe(edges, 2400, 1080, 460, 995, 0, -50)
                        && !TouchInputController.systemSwipe(edges, 2400, 1080, 460, 1040, 90, -1)
                        && !TouchInputController.systemSwipe(edges, 2400, 1080, 460, 1040, 0, 60),
                "letterbox, dock, parallel movement and outward movement keep their normal input");
    }

    private void sessionValues() {
        Context context = getTargetContext();
        require(contrast(SessionPalette.CARD_DETAIL, SessionPalette.CARD) >= 4.5
                && contrast(SessionPalette.LABEL, SessionPalette.SELECTED_FILL) >= 4.5,
                "small text is legible on both card and selected backgrounds");
        require(contrast(SessionPalette.MOUSE_FILL, SessionPalette.MOUSE_LINE) >= 4,
                "wheel arrows and button dividers stand out on the mouse body");
        android.widget.LinearLayout card = SessionWidgets.card(context);
        var row = SessionWidgets.row(context, 0, "Device", "A named desktop with a long window title", false, null);
        SessionWidgets.addRow(card, row);
        var decoder = SessionWidgets.row(context, 0, "Decoder", "codec\nlatency\ninput\noutput\nresets", false, null);
        SessionWidgets.addRow(card, decoder);
        var labels = (android.widget.LinearLayout) row.getChildAt(0);
        for (int dp : new int[] {240, 1000, 240}) {
            int width = SessionWidgets.dp(context, dp);
            card.measure(android.view.View.MeasureSpec.makeMeasureSpec(width, android.view.View.MeasureSpec.EXACTLY), 0);
            card.layout(0, 0, width, card.getMeasuredHeight());
            var title = labels.getChildAt(0);
            var value = labels.getChildAt(1);
            require(title.getWidth() > 0 && value.getWidth() > 0 && value.getBottom() <= labels.getHeight()
                    && row.getHeight() >= SessionWidgets.dp(context, 56), "session details fit their row");
            require(dp == 240 ? title.getBottom() <= value.getTop() : title.getRight() <= value.getLeft(),
                    "stack long session details and restore inline layout when space returns");
            var summary = (android.widget.TextView) ((android.widget.LinearLayout) decoder.getChildAt(0)).getChildAt(1);
            require(summary.getLineCount() >= 5 && summary.getLayout().getEllipsisCount(summary.getLineCount() - 1) == 0,
                    "the last decoder diagnostic remains readable");
        }
    }

    private static double contrast(int lighter, int darker) {
        return (android.graphics.Color.luminance(lighter) + .05) / (android.graphics.Color.luminance(darker) + .05);
    }

    private void operationsSheet() {
        Context context = getTargetContext();
        FrameLayout stage = new FrameLayout(context);
        OperationsSheet sheet = new OperationsSheet(context);
        stage.addView(sheet);
        int[] clicks = {0};
        android.view.View button = new android.view.View(context);
        button.setOnClickListener(v -> clicks[0]++);
        sheet.addView(button, new android.widget.LinearLayout.LayoutParams(-1, -1));
        require(sheet.getVisibility() == android.view.View.GONE, "sheet starts hidden");
        for (int[] size : new int[][] {{855, 360, 342, 360}, {1400, 740, 390, 740}, {400, 900, 400, 360},
                {820, 1200, 560, 480}, {280, 240, 280, 240}, {210, 280, 210, 280}}) {
            boolean landscape = size[0] > size[1];
            sheet.position(landscape);
            sheet.show();
            int width = SessionWidgets.dp(context, size[0]), height = SessionWidgets.dp(context, size[1]);
            stage.measure(android.view.View.MeasureSpec.makeMeasureSpec(width, android.view.View.MeasureSpec.EXACTLY),
                    android.view.View.MeasureSpec.makeMeasureSpec(height, android.view.View.MeasureSpec.EXACTLY));
            stage.layout(0, 0, width, height);
            require(Math.abs(sheet.getWidth() - SessionWidgets.dp(context, size[2])) <= 1
                            && Math.abs(sheet.getHeight() - SessionWidgets.dp(context, size[3])) <= 1
                            && sheet.getBottom() == height && (landscape ? sheet.getRight() == width
                            : Math.abs(sheet.getLeft() * 2 + sheet.getWidth() - width) <= 1),
                    "sheet fits and anchors to the usable desktop");
            if (android.animation.ValueAnimator.areAnimatorsEnabled()) {
                require(!sheet.interactive() && sheet.getImportantForAccessibility() ==
                        android.view.View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS, "sliding controls stay hidden");
                mouseSample(sheet, MotionEvent.ACTION_DOWN, 28, 26);
                mouseSample(sheet, MotionEvent.ACTION_UP, 28, 26);
                require(clicks[0] == 0, "sliding controls cannot activate");
            }
            sheet.hide();
            require(!sheet.interactive() && sheet.getVisibility() == android.view.View.GONE, "sheet cancels a pending entrance");
        }
    }

    private void quickActions() {
        for (int[] scenario : new int[][] {
                // Width in dp, font percentage, actions, requested first, visible, clamped first.
                {292, 100, 7, 0, 4, 0}, {363, 100, 7, 6, 4, 3}, {246, 100, 7, 2, 3, 2},
                {360, 120, 7, 1, 3, 1}, {360, 160, 7, 4, 2, 4}, {320, 200, 7, 3, 1, 3},
                {320, 100, 3, 1, 3, 0}}) {
            android.content.res.Configuration config = new android.content.res.Configuration();
            config.fontScale = scenario[1] / 100f;
            Context context = getTargetContext().createConfigurationContext(config);
            int[] first = {-1}, clicks = {0};
            QuickActionStrip strip = new QuickActionStrip(context, scenario[3], index -> first[0] = index);
            new FrameLayout(context).addView(strip);
            int width = SessionWidgets.dp(context, scenario[0]);
            for (int i = 0; i < scenario[2]; i++) strip.add(context.getString(R.string.panel_game),
                    R.drawable.qd_session_game, i == 0, () -> clicks[0]++);
            strip.measure(android.view.View.MeasureSpec.makeMeasureSpec(width, android.view.View.MeasureSpec.EXACTLY), 0);
            strip.layout(0, 0, width, strip.getMeasuredHeight());
            android.widget.LinearLayout tiles = (android.widget.LinearLayout) strip.getChildAt(0);
            int start = first[0], end = start + scenario[4] - 1;
            require(start == scenario[5] && tiles.getChildAt(start).getLeft() == strip.getScrollX()
                    && tiles.getChildAt(end).getRight() == strip.getScrollX() + width, "quick actions show whole columns");
            require((strip.getPaddingBottom() > 0) == (scenario[2] > scenario[4]), "show indicator only for overflow");
            require(tiles.getChildAt(0).isSelected() && tiles.getChildAt(start).getHeight() >= SessionWidgets.dp(context, 72),
                    "quick actions maintain state and touch targets");
            tiles.getChildAt(start).performClick();
            require(clicks[0] == 1, "activate a single quick action");
            if (scenario[0] == 292) {
                mouseSample(strip, MotionEvent.ACTION_DOWN, 252, 36);
                mouseSample(strip, MotionEvent.ACTION_MOVE, 215, 36);
                mouseSample(strip, MotionEvent.ACTION_MOVE, 110, 36);
                mouseSample(strip, MotionEvent.ACTION_CANCEL, 110, 36);
                require(strip.getScrollX() > 0 && first[0] > 0 && clicks[0] == 1,
                        "a sideways drag starting on an action scrolls without activating it");
            }
        }
    }

    private void modeSelector() {
        ArrayList<Integer> selected = new ArrayList<>();
        TouchModeSelector mode = new TouchModeSelector(getTargetContext(), true, selected::add);
        require(mode.getChildAt(0).isSelected(), "direct touch starts selected");
        mode.getChildAt(1).performClick();
        require(!mode.getChildAt(0).isSelected() && mode.getChildAt(1).isSelected(), "mode updates before settling");
        mode.getChildAt(1).performClick();
        mode.getChildAt(0).performClick();
        require(selected.equals(List.of(1, 0)), "mode reversal updates exactly once per change");
    }

    private void keyboardPages() {
        Context context = getTargetContext();
        int[] selected = {0}, clicks = {0};
        FrameLayout letters = new FrameLayout(context);
        FrameLayout functions = new FrameLayout(context);
        for (FrameLayout page : new FrameLayout[] {letters, functions}) {
            page.setMinimumHeight(300);
            page.setOnClickListener(view -> clicks[0]++);
        }
        KeyboardPager pager = new KeyboardPager(context, letters, functions, 0, index -> selected[0] = index);
        pager.measure(android.view.View.MeasureSpec.makeMeasureSpec(1000, android.view.View.MeasureSpec.EXACTLY),
                android.view.View.MeasureSpec.makeMeasureSpec(300, android.view.View.MeasureSpec.EXACTLY));
        pager.layout(0, 0, 1000, 300);
        long start = SystemClock.uptimeMillis();
        swipeSample(pager, start, 0, MotionEvent.ACTION_DOWN, 850);
        swipeSample(pager, start, 110, MotionEvent.ACTION_MOVE, 500);
        require(letters.getTranslationX() == -350 && functions.getTranslationX() == 650,
                "both key rows follow the same drag distance");
        swipeSample(pager, start, 170, MotionEvent.ACTION_CANCEL, 500);
        require(selected[0] == 0 && clicks[0] == 0, "cancel retains the original page and sends no key");
        pager.setVisibility(android.view.View.GONE);
        pager.setVisibility(android.view.View.VISIBLE);
        require(letters.getTranslationX() == 0, "dismissal resets an interrupted swipe");
        swipeSample(pager, start, 210, MotionEvent.ACTION_DOWN, 850);
        swipeSample(pager, start, 380, MotionEvent.ACTION_MOVE, 110);
        swipeSample(pager, start, 400, MotionEvent.ACTION_UP, 110);
        require(selected[0] == 1 && clicks[0] == 0, "horizontal swipe only switches pages");
        pager.setVisibility(android.view.View.GONE);
        require(functions.getTranslationX() == 0, "function page stays selected");
    }

    private void swipeSample(android.view.View view, long start, long offset, int action, float x) {
        MotionEvent event = MotionEvent.obtain(start, start + offset, action, x, 100, 0);
        try { view.dispatchTouchEvent(event); } finally { event.recycle(); }
    }

    private void setup() {
        Context context = getTargetContext();
        FrameLayout stage = new FrameLayout(context);
        FrameLayout zoom = new FrameLayout(context);
        CursorOverlayView cursor = new CursorOverlayView(context);
        stage.layout(0, 0, 1000, 1000);
        cursor.layout(0, 250, 1000, 750);
        controller = new TouchInputController(context, stage, zoom, cursor, new TouchInputController.Callback() {
            public long sessionHandle() { return 0; }
            public boolean canInjectControl() { return inject; }
            public long activeModifierFlags() { return 0; }
            public void consumeOneShotModifiers() {}
            public int remoteWidth() { return 1600; }
            public int remoteHeight() { return 800; }
            public boolean supportsRelativeMouse() { return false; }
            public void onZoomChanged(float scale) {}
            public void onDragChanged(boolean dragging) {}
        });
        require(controller.getTouchMode() == TouchInputController.MODE_DIRECT_TOUCH, "new session defaults to direct touch");
        cursor.setCursorPosition(.25, .75);
        controller.onStageLayoutChanged();
        float[] portrait = controller.cursorStagePoint();
        require(portrait[0] == 250 && portrait[1] == 625, "portrait projection includes letterbox");
        stage.layout(0, 0, 1600, 800);
        cursor.layout(0, 0, 1600, 800);
        controller.onStageLayoutChanged();
        float[] landscape = controller.cursorStagePoint();
        require(landscape[0] == 400 && landscape[1] == 600, "landscape projection preserves normalized cursor");
        inject = true;
        controller.setDirectMouseExpanded(true);
        controller.movePointerToStagePoint(1650, 820, false);
        var limits = new VirtualMouseGeometry(1600, 800, context.getResources().getDisplayMetrics().density);
        float[] corner = controller.cursorStagePoint();
        double[] normalized = controller.viewToNormalized(corner[0], corner[1]);
        require(Math.abs(corner[0] - limits.right) < .01 && Math.abs(corner[1] - limits.bottom) < .01
                && normalized[0] == 1 && normalized[1] == 1, "bottom right keeps buttons and accurate inverse projection");
        require(!controller.movePointerToStagePoint(corner[0] + 10, corner[1] + 10, true), "stop at the remote edge");
        require(controller.movePointerToStagePoint(corner[0] - 1, corner[1] - 1, false)
                && cursor.getNormX() < 1 && cursor.getNormY() < 1, "immediate reverse at a remote corner");
        controller.updateHostPosition(.2, .3);
        controller.setMouseButtonDown(0, true);
        controller.updateHostPosition(.8, .8);
        require(cursor.getNormX() == .2 && cursor.getNormY() == .3, "remote motion follows only while idle");
        controller.setMouseButtonDown(0, false);
        controller.setDirectMouseExpanded(false);
        require(zoom.getTranslationX() == 0 && zoom.getTranslationY() == 0, "closing recenters the fitted desktop");
        inject = false;
        stage.layout(0, 0, 1000, 1000);
        cursor.layout(0, 250, 1000, 750);
        controller.onStageLayoutChanged();
        surface = new CollaborationSurface(context, controller, () -> inject, text -> commands.add(json(text)));
        surface.geometry(1600, 800);
        surface.capabilities(json("{\"annotation\":true,\"pen\":true,\"touch\":true}"));
        surface.permissions(json("{\"revision\":1,\"view\":true,\"annotate\":true,\"pen\":true,\"touch\":true}"));
        declare(1);
        presented(1);
    }

    private void viewOnly() {
        require(!touch(MotionEvent.ACTION_DOWN, MotionEvent.TOOL_TYPE_FINGER, 4), "view-only touch stays out of the injection lane");
        surface.setDrawing(true);
        require(touch(MotionEvent.ACTION_DOWN, MotionEvent.TOOL_TYPE_FINGER, 4), "view-only marker accepts a finger");
        require(lastSurface().optInt("lane") == 0, "view-only finger sends annotation");
        touch(MotionEvent.ACTION_UP, MotionEvent.TOOL_TYPE_FINGER, 4);
        surface.setDrawing(false);
    }

    private void replaceDisplay() {
        surface.setDrawing(true);
        declare(2);
        int sent = updates().size();
        touch(MotionEvent.ACTION_DOWN, MotionEvent.TOOL_TYPE_FINGER, 4);
        touch(MotionEvent.ACTION_UP, MotionEvent.TOOL_TYPE_FINGER, 4);
        require(updates().size() == sent, "the previous same-size frame cannot arm a replacement display");
        presented(2);
        surface.setDrawing(false);
    }

    private void pen() {
        inject = true;
        require(!touch(MotionEvent.ACTION_DOWN, MotionEvent.TOOL_TYPE_MOUSE, 0), "mouse retains the legacy pointer path");
        require(touch(MotionEvent.ACTION_DOWN, MotionEvent.TOOL_TYPE_STYLUS, 8), "stylus enters the pen lane");
    }

    private void penExit() {
        JSONObject update = lastSurface();
        require(update.optInt("lane") == 1, "stylus sends a pen packet");
        JSONObject point = update.optJSONArray("points").optJSONObject(0);
        require(point.optInt("pressure") == 6300 && point.optInt("tiltY") != 0, "synthetic stylus pressure and tilt survive");
        require(point.optInt("x") == 3000 && point.optInt("y") == 4000, "stylus maps through the aspect-fitted image");
        MotionEvent event = event(MotionEvent.ACTION_HOVER_EXIT, MotionEvent.TOOL_TYPE_STYLUS, 8);
        surface.penLeft(event);
        event.recycle();
        require(lastSurface().optString("action").equals("end"), "leaving the pen surface releases it");
    }

    private void multitouch() {
        touch(MotionEvent.ACTION_DOWN, MotionEvent.TOOL_TYPE_FINGER, 8);
        touch(MotionEvent.ACTION_POINTER_DOWN | (1 << MotionEvent.ACTION_POINTER_INDEX_SHIFT), MotionEvent.TOOL_TYPE_FINGER, 8, 17);
        touch(MotionEvent.ACTION_POINTER_UP | (0 << MotionEvent.ACTION_POINTER_INDEX_SHIFT), MotionEvent.TOOL_TYPE_FINGER, 8, 17);
        touch(MotionEvent.ACTION_UP, MotionEvent.TOOL_TYPE_FINGER, 17);
    }

    private void checkMultitouch() {
        List<JSONObject> finger = updates().stream().filter(update -> update.optInt("lane") == 2).collect(java.util.stream.Collectors.toList());
        require(finger.size() == 4, "begin, membership additions/removals and end survive coalescing");
        require(finger.get(1).optJSONArray("points").length() == 2, "two contacts are present");
        require(finger.get(2).optJSONArray("points").optJSONObject(0).optInt("id") == 1, "the retained finger keeps its ID");
        require(finger.get(3).optString("action").equals("end"), "touch end releases all contacts");
    }

    private void quickContacts() {
        touch(MotionEvent.ACTION_DOWN, MotionEvent.TOOL_TYPE_FINGER, 3);
        touch(MotionEvent.ACTION_UP, MotionEvent.TOOL_TYPE_FINGER, 3);
        touch(MotionEvent.ACTION_DOWN, MotionEvent.TOOL_TYPE_FINGER, 5);
        touch(MotionEvent.ACTION_UP, MotionEvent.TOOL_TYPE_FINGER, 5);
    }

    private void checkQuickContacts() {
        List<JSONObject> finger = updates().stream().filter(update -> update.optInt("lane") == 2)
                .collect(java.util.stream.Collectors.toList());
        require(finger.size() == 8, "two rapid taps retain both pairs of boundaries");
        for (int i = 4; i < 8; i++) {
            require(finger.get(i).optString("action").equals(i % 2 == 0 ? "begin" : "end"), "ordered touch boundaries");
        }
    }

    private void edgeFinger(int action, float x, float y) {
        MotionEvent finger = event(action, MotionEvent.TOOL_TYPE_FINGER, 6);
        try {
            finger.setLocation(x, y);
            require(surface.touch(finger), "negotiated edge touch cannot fall through to mouse input");
        } finally { finger.recycle(); }
    }

    private void edgeContacts() {
        controller.setSystemGestures(android.graphics.Insets.of(70, 0, 70, 84));
        edgeFinger(MotionEvent.ACTION_DOWN, 998, 442);
        edgeFinger(MotionEvent.ACTION_CANCEL, 997, 442);
        edgeFinger(MotionEvent.ACTION_DOWN, 4, 440);
        edgeFinger(MotionEvent.ACTION_MOVE, 128, 448);
        edgeFinger(MotionEvent.ACTION_UP, 168, 448);
        edgeFinger(MotionEvent.ACTION_DOWN, 12, 440);
        edgeFinger(MotionEvent.ACTION_MOVE, 13, 441);
        edgeFinger(MotionEvent.ACTION_UP, 13, 441);
        edgeFinger(MotionEvent.ACTION_DOWN, 980, 440);
        edgeFinger(MotionEvent.ACTION_MOVE, 980, 570);
        edgeFinger(MotionEvent.ACTION_UP, 980, 570);
    }

    private void checkEdgeContacts() {
        List<JSONObject> finger = updates().stream().filter(update -> update.optInt("lane") == 2)
                .collect(java.util.stream.Collectors.toList());
        require(finger.size() == 12 && finger.get(8).optJSONArray("points").optJSONObject(0).optInt("x") == 120
                && finger.get(10).optJSONArray("points").optJSONObject(0).optInt("x") == 9800
                && "end".equals(finger.get(11).optString("action")),
                "only the edge tap and parallel drag reach the remote touch surface");
        edgeFinger(MotionEvent.ACTION_DOWN, 42, 440);
    }

    private void releaseEdgeContact() {
        require(lastSurface().optJSONArray("points").optJSONObject(0).optInt("x") == 420,
                "stationary edge contact reaches the host before release");
        edgeFinger(MotionEvent.ACTION_CANCEL, 42, 440);
        require("end".equals(lastSurface().optString("action")), "interrupted edge hold releases the host");
        commands.clear();
        edgeFinger(MotionEvent.ACTION_DOWN, 30, 440);
        surface.pendingDisplay(true);
        surface.pendingDisplay(false);
        edgeFinger(MotionEvent.ACTION_UP, 30, 440);
        edgeFinger(MotionEvent.ACTION_DOWN, 32, 440);
        touch(MotionEvent.ACTION_POINTER_DOWN | (1 << MotionEvent.ACTION_POINTER_INDEX_SHIFT), MotionEvent.TOOL_TYPE_FINGER, 6, 8);
        touch(MotionEvent.ACTION_POINTER_UP, MotionEvent.TOOL_TYPE_FINGER, 6, 8);
        touch(MotionEvent.ACTION_UP, MotionEvent.TOOL_TYPE_FINGER, 8);
        controller.setSystemGestures(android.graphics.Insets.NONE);
    }

    private void checkEdgePair() {
        var pair = updates();
        require(pair.size() == 4 && pair.get(0).optJSONArray("points").optJSONObject(0).optInt("x") == 320
                && pair.get(1).optJSONArray("points").length() == 2
                && pair.get(2).optJSONArray("points").optJSONObject(0).optInt("id") == 1
                && "end".equals(pair.get(3).optString("action")), "retired edge touch cancelled, second finger keeps its ID");
    }

    private void inputRoutes() {
        require(List.of(GameTouchKeys.parse(GameTouchKeys.DEFAULT)).equals(List.of("W", "A", "S", "D", "LEFT", "RIGHT")),
                "default touch-key layout");
        require(List.of(GameTouchKeys.parse("z q s d j l")).equals(List.of("Z", "Q", "S", "D", "J", "L")),
                "alternate keyboard layout import");
        require(GameTouchKeys.parse("W W S D LEFT RIGHT") == null && GameTouchKeys.parse("W A S D A+B RIGHT") == null,
                "ambiguous or multi-key binding rejected");

        ArrayList<String> text = new ArrayList<>();
        ArrayList<Integer> taps = new ArrayList<>();
        RemoteImeInput editor = new RemoteImeInput(getTargetContext(), () -> inject,
                (value, enter, composed) -> text.add(value + ":" + enter + ":" + composed), taps::add);
        InputConnection connection = editor.onCreateInputConnection(new EditorInfo());
        require(connection != null, "native editor input connection");
        connection.commitText("x", 1);
        editor.flush(false);
        require(text.equals(List.of("x:false:false")), "ordinary key text");
        connection.beginBatchEdit();
        connection.setComposingText("nihon", 1);
        editor.flush(false);
        require(text.size() == 1, "marked text or active batch reached the session");
        connection.commitText("日本", 1);
        editor.flush(false);
        require(text.size() == 1, "commit reached session before batch completion");
        connection.endBatchEdit();
        editor.flush(false);
        require(text.equals(List.of("x:false:false", "日本:false:true")), "selected candidate committed once");

        if (Build.VERSION.SDK_INT >= 33) {
            connection.setComposingText("한글", 1, null);
        } else {
            connection.setComposingText("한글", 1);
        }
        connection.finishComposingText();
        editor.flush(true);
        require(text.equals(List.of("x:false:false", "日本:false:true", "한글:true:true")), "span-only finish committed with return");
        connection.setComposingText("cancel", 1);
        editor.discard();
        editor.flush(false);
        require(text.size() == 3 && taps.isEmpty(), "cancel discarded candidate and avoided a remote backspace");

        inject = false;
        connection.commitText("revoked", 1);
        editor.flush(false);
        require(text.size() == 3, "revoked input reached session");
        editor.discard();
        inject = true;
        connection.deleteSurroundingText(1, 0);
        editor.flush(false);
        require(taps.equals(List.of(0x33)), "ordinary backspace forwarded once");
    }

    private boolean touch(int action, int tool, int... ids) {
        MotionEvent event = event(action, tool, ids);
        try { return surface.touch(event); } finally { event.recycle(); }
    }

    private MotionEvent event(int action, int tool, int... ids) {
        if (action == MotionEvent.ACTION_DOWN) time = SystemClock.uptimeMillis();
        MotionEvent.PointerProperties[] properties = new MotionEvent.PointerProperties[ids.length];
        MotionEvent.PointerCoords[] coordinates = new MotionEvent.PointerCoords[ids.length];
        for (int i = 0; i < ids.length; i++) {
            properties[i] = new MotionEvent.PointerProperties();
            properties[i].id = ids[i];
            properties[i].toolType = tool;
            coordinates[i] = new MotionEvent.PointerCoords();
            coordinates[i].x = 300 + i * 100;
            coordinates[i].y = 450;
            coordinates[i].pressure = 0.63f;
            coordinates[i].setAxisValue(MotionEvent.AXIS_TILT, 0.5f);
        }
        int source = switch (tool) {
            case MotionEvent.TOOL_TYPE_STYLUS -> InputDevice.SOURCE_STYLUS;
            case MotionEvent.TOOL_TYPE_MOUSE -> InputDevice.SOURCE_MOUSE;
            default -> InputDevice.SOURCE_TOUCHSCREEN;
        };
        return MotionEvent.obtain(time, SystemClock.uptimeMillis(), action, ids.length, properties, coordinates,
                0, 0, 1, 1, 0, 0, source, 0);
    }

    private void declare(int epoch) {
        surface.declare(json("{\"canvasGeneration\":" + epoch + ",\"canvasBinding\":{\"sessionID\":\"" + session
                + "\",\"transportEpoch\":1,\"codecEpoch\":" + epoch + "},\"width\":1600,\"height\":800}"));
    }

    private void presented(int epoch) {
        var stream = new VideoSurfaceDecoder.Identity(session, 1, epoch);
        surface.presented(new VideoSurfaceDecoder.Presented(stream, 1600, 800));
    }

    private JSONObject lastSurface() {
        List<JSONObject> updates = updates();
        return updates.get(updates.size() - 1);
    }

    private List<JSONObject> updates() {
        return commands.stream().filter(command -> command.optString("op").equals("collaborationSurface")).collect(java.util.stream.Collectors.toList());
    }

    private static JSONObject json(String text) {
        try { return new JSONObject(text); } catch (JSONException error) { throw new AssertionError(error); }
    }

    private static void require(boolean condition, String label) {
        if (!condition) throw new AssertionError(label);
    }
}
