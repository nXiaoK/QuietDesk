package local.quietdesk.mobile.session;

import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewConfiguration;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.UUID;
import java.util.function.BooleanSupplier;
import java.util.function.Consumer;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

final class CollaborationSurface extends View {
    private static final int ANNOTATION = 0, PEN = 1, TOUCH = 2;
    private static final int MAX_POINTS = 4096;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final Consumer<String> send;
    private final TouchInputController input;
    private final BooleanSupplier canInject;
    private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final ArrayList<JSONArray> localInk = new ArrayList<>();
    private final ArrayList<JSONArray> peerInk = new ArrayList<>();
    private final HashMap<Integer, Integer> contactIds = new HashMap<>();
    private final ArrayDeque<ContactUpdate> transitions = new ArrayDeque<>();
    private final Runnable transmit = this::transmitContacts;
    private final Runnable startEdgeContact = this::acceptEdgeDown;
    private MotionEvent edgeDown;

    private JSONObject capabilities;
    private JSONObject permissions;
    private VideoSurfaceDecoder.Presented declared, presented;
    private long generation;
    private int videoWidth, videoHeight;
    private boolean drawing, ownsGesture, displayPending;
    private int lane = -1, nextContactId, localPoints, peerPoints;
    private int lastX = -1, lastY;
    private long lastInk, nextContactAt;
    private JSONArray contacts;
    private int sentLane = -1;
    private record ContactUpdate(int lane, String action, JSONArray points) {}

    CollaborationSurface(Context context, TouchInputController input, BooleanSupplier canInject, Consumer<String> send) {
        super(context);
        this.input = input;
        this.canInject = canInject;
        this.send = send;
        paint.setStrokeWidth(3 * getResources().getDisplayMetrics().density);
        paint.setStrokeCap(Paint.Cap.ROUND);
        setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_NO);
    }

    void capabilities(JSONObject value) { capabilities = value; }

    void permissions(JSONObject value) {
        if (permissions == null || value == null || permissions.optLong("revision") != value.optLong("revision")) cancelGesture();
        permissions = value;
        if (!canDraw() && drawing) setDrawing(false);
    }

    boolean canDraw() {
        return capability("annotation") && allowed("annotate");
    }

    boolean isDrawing() { return drawing; }

    void setDrawing(boolean enabled) {
        cancelGesture();
        if (!enabled && drawing) {
            clearInk();
            clearPeer();
        }
        drawing = enabled;
        send.accept("{\"op\":\"annotationConsent\",\"enabled\":" + enabled + "}");
    }

    void clearInk() {
        if (activeCanvas() != 0) sendPoints(ANNOTATION, "clear", new JSONArray());
        localInk.clear();
        localPoints = 0;
        invalidate();
    }

    void declare(JSONObject state) {
        long nextGeneration = state == null ? 0 : state.optLong("canvasGeneration");
        VideoSurfaceDecoder.Presented next = null;
        JSONObject binding = state == null ? null : state.optJSONObject("canvasBinding");
        if (binding != null && nextGeneration != 0) {
            try {
                var identity = new VideoSurfaceDecoder.Identity(UUID.fromString(binding.getString("sessionID")),
                        binding.getLong("transportEpoch"), binding.getLong("codecEpoch"));
                next = new VideoSurfaceDecoder.Presented(identity, state.getInt("width"), state.getInt("height"));
            } catch (IllegalArgumentException | JSONException ignored) {
            }
        }
        if (generation != nextGeneration || !java.util.Objects.equals(declared, next)) {
            cancelGesture();
            localInk.clear();
            localPoints = 0;
            clearPeer();
        }
        generation = nextGeneration;
        declared = next;
    }

    void presented(VideoSurfaceDecoder.Presented value) {
        if (java.util.Objects.equals(presented, value)) return;
        cancelGesture();
        presented = value;
        if (activeCanvas() == 0) {
            localInk.clear();
            localPoints = 0;
            clearPeer();
        }
        JSONObject event = new JSONObject();
        try {
            event.put("op", "canvasPresented");
            if (value != null && value.stream() != null) {
                var identity = value.stream();
                event.put("stream", new JSONObject().put("sessionID", identity.sessionID().toString())
                        .put("transportEpoch", identity.transportEpoch()).put("codecEpoch", identity.codecEpoch()));
                event.put("width", value.width()).put("height", value.height());
            }
            send.accept(event.toString());
        } catch (JSONException e) {
            throw new IllegalStateException(e);
        }
    }

    void reset() {
        setDrawing(false);
        capabilities = null;
        permissions = null;
        displayPending = false;
        declare(null);
        presented(null);
    }

    void drawPeer(JSONArray points) {
        if (!drawing || activeCanvas() == 0 || points == null || peerPoints + points.length() > MAX_POINTS) return;
        peerInk.add(points);
        peerPoints += points.length();
        invalidate();
    }

    void clearPeer() {
        peerInk.clear();
        peerPoints = 0;
        invalidate();
    }

    @Override protected void onDraw(Canvas canvas) {
        super.onDraw(canvas);
        paint.setColor(0xfff6bd52);
        drawInk(canvas, peerInk);
        paint.setColor(0xff4fe6dc);
        drawInk(canvas, localInk);
    }

    private void drawInk(Canvas canvas, ArrayList<JSONArray> ink) {
        for (JSONArray line : ink) {
            float fromX = 0, fromY = 0;
            for (int i = 0; i < line.length(); i++) {
                JSONObject point = line.optJSONObject(i);
                float x = point.optInt("x") * getWidth() / 10_000f;
                float y = point.optInt("y") * getHeight() / 10_000f;
                if (line.length() == 1) canvas.drawPoint(x, y, paint);
                if (i != 0) canvas.drawLine(fromX, fromY, x, y, paint);
                fromX = x;
                fromY = y;
            }
        }
    }

    void geometry(int width, int height) {
        if (videoWidth != width || videoHeight != height) cancelGesture();
        videoWidth = width;
        videoHeight = height;
    }

    void pendingDisplay(boolean pending) {
        if (pending && !displayPending) cancelGesture();
        displayPending = pending;
    }

    private long activeCanvas() {
        return !displayPending && declared != null && declared.equals(presented)
                && declared.width() == videoWidth && declared.height() == videoHeight ? generation : 0;
    }

    private boolean capability(String key) { return capabilities != null && capabilities.optBoolean(key); }
    private boolean allowed(String key) { return permissions != null && permissions.optBoolean("view") && permissions.optBoolean(key); }

    boolean touch(MotionEvent event) {
        int action = event.getActionMasked();
        if (action == MotionEvent.ACTION_DOWN) {
            if (contacts != null) cancelGesture();
            resetGesture();
            ownsGesture = false;
            int tool = event.getToolType(0);
            if (drawing && canDraw()) lane = ANNOTATION;
            else if (canInject.getAsBoolean() && (tool == MotionEvent.TOOL_TYPE_STYLUS || tool == MotionEvent.TOOL_TYPE_ERASER)
                    && capability("pen") && allowed("pen")) lane = PEN;
            else if (canInject.getAsBoolean() && tool == MotionEvent.TOOL_TYPE_FINGER
                    && input.getTouchMode() == TouchInputController.MODE_DIRECT_TOUCH && capability("touch") && allowed("touch")) lane = TOUCH;
            if (lane < 0) return false;
            ownsGesture = true;
            // A negotiated gesture in a letterbox or on a retiring frame cannot become a mouse click.
            if (activeCanvas() == 0 || point(event, 0, 0, false, false) == null) lane = -1;
            // Native touch sends a begin packet immediately. Only a finger in the system gesture
            // inset must first resolve to a tap, hold, parallel drag or multi-finger gesture.
            if (lane == TOUCH && input.edgeMotion(event.getX(), event.getY(), 0, 0) == TouchInputController.EdgeMotion.PENDING) {
                edgeDown = MotionEvent.obtainNoHistory(event);
                handler.postAtTime(startEdgeContact, event.getDownTime() + ViewConfiguration.getTapTimeout());
                return true;
            }
        }
        if (!ownsGesture) return false;
        if (edgeDown != null) {
            float x = edgeDown.getX(), y = edgeDown.getY();
            var motion = input.edgeMotion(x, y, event.getX() - x, event.getY() - y);
            if (action == MotionEvent.ACTION_CANCEL || (action == MotionEvent.ACTION_MOVE || action == MotionEvent.ACTION_UP)
                    && motion == TouchInputController.EdgeMotion.SYSTEM) {
                resetGesture();
            } else if (action == MotionEvent.ACTION_MOVE && motion == TouchInputController.EdgeMotion.PENDING) {
                return true;
            } else {
                acceptEdgeDown();
            }
        }
        if (lane < 0) {
            if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL) ownsGesture = false;
            return true;
        }
        if (action != MotionEvent.ACTION_CANCEL) {
            if (lane == ANNOTATION) annotate(event);
            else if (action != MotionEvent.ACTION_UP) updateContacts(event);
        }
        if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL) {
            if (action == MotionEvent.ACTION_UP && contacts != null) {
                contacts = null;
                transitions.addLast(new ContactUpdate(lane, "end", new JSONArray()));
                scheduleContacts();
                lastX = -1;
            } else {
                cancelGesture();
            }
            ownsGesture = false;
        }
        return true;
    }

    void penLeft(MotionEvent event) {
        int tool = event.getToolType(0);
        if (event.getActionMasked() == MotionEvent.ACTION_HOVER_EXIT && lane == PEN
                && (tool == MotionEvent.TOOL_TYPE_STYLUS || tool == MotionEvent.TOOL_TYPE_ERASER)) cancelGesture();
    }

    void cancelGesture() {
        handler.removeCallbacks(transmit);
        if (sentLane >= 0) sendPoints(sentLane, "end", new JSONArray());
        transitions.clear();
        sentLane = -1;
        resetGesture();
    }

    private void acceptEdgeDown() {
        MotionEvent down = edgeDown;
        if (down == null) return;
        handler.removeCallbacks(startEdgeContact);
        edgeDown = null;
        try {
            if (canInject.getAsBoolean() && activeCanvas() != 0 && capability("touch") && allowed("touch")) {
                updateContacts(down);
            } else {
                resetGesture();
            }
        } finally {
            down.recycle();
        }
    }

    private void resetGesture() {
        if (edgeDown != null) {
            handler.removeCallbacks(startEdgeContact);
            edgeDown.recycle();
            edgeDown = null;
        }
        contacts = null;
        lane = -1;
        nextContactId = 0;
        contactIds.clear();
        lastX = -1;
    }

    private void annotate(MotionEvent event) {
        if (event.getPointerCount() != 1) { lastX = -1; return; }
        long now = SystemClock.uptimeMillis();
        if (now < lastInk + 17) return;
        JSONObject point = point(event, 0, 0, false, false);
        if (point == null) { lastX = -1; return; }
        JSONArray batch = new JSONArray();
        if (lastX >= 0) batch.put(position(0, lastX, lastY));
        batch.put(point);
        if (localPoints + batch.length() > MAX_POINTS) return;
        sendPoints(ANNOTATION, "points", batch);
        localInk.add(batch);
        localPoints += batch.length();
        lastX = point.optInt("x");
        lastY = point.optInt("y");
        lastInk = now;
        invalidate();
    }

    private void updateContacts(MotionEvent event) {
        int action = event.getActionMasked();
        boolean pen = lane == PEN;
        JSONArray points = new JSONArray();
        for (int i = 0; i < event.getPointerCount(); i++) {
            if (action == MotionEvent.ACTION_POINTER_UP && i == event.getActionIndex()) continue;
            int tool = event.getToolType(i);
            if (pen ? tool != MotionEvent.TOOL_TYPE_STYLUS && tool != MotionEvent.TOOL_TYPE_ERASER
                    : tool != MotionEvent.TOOL_TYPE_FINGER) continue;
            int osId = event.getPointerId(i);
            Integer id = pen ? Integer.valueOf(0) : contactIds.get(osId);
            JSONObject point;
            if (id != null) {
                point = point(event, i, id, pen, true);
            } else if (nextContactId < 10) {
                point = point(event, i, nextContactId, false, false);
                if (point != null) contactIds.put(osId, nextContactId++);
            } else {
                point = null;
            }
            if (point != null) points.put(point);
            if (pen) break;
        }
        if (action == MotionEvent.ACTION_POINTER_UP) contactIds.remove(event.getPointerId(event.getActionIndex()));
        if (points.length() == 0 || transitions.size() >= 24) {
            cancelGesture();
            return;
        }
        if (contacts == null || points.length() != contacts.length()) {
            transitions.addLast(new ContactUpdate(lane, contacts == null ? "begin" : "update", points));
        }
        contacts = points;
        scheduleContacts();
    }

    private void scheduleContacts() {
        handler.removeCallbacks(transmit);
        handler.postAtTime(transmit, Math.max(nextContactAt, SystemClock.uptimeMillis()));
    }

    private void transmitContacts() {
        if (activeCanvas() == 0 || !canInject.getAsBoolean()) {
            cancelGesture();
            return;
        }
        ContactUpdate update = transitions.pollFirst();
        if (update == null && contacts == null) return;
        if (update == null) update = new ContactUpdate(lane, "update", contacts);
        sendPoints(update.lane(), update.action(), update.points());
        sentLane = "end".equals(update.action()) ? -1 : update.lane();
        long now = SystemClock.uptimeMillis();
        nextContactAt = now + 10;
        if (!transitions.isEmpty()) handler.postAtTime(transmit, nextContactAt);
        else if (contacts != null) handler.postAtTime(transmit, now + 100);
    }

    private JSONObject point(MotionEvent event, int index, int id, boolean pen, boolean clip) {
        double[] xy = input.viewToNormalized(event.getX(index), event.getY(index));
        if (!clip && !(xy[0] >= 0 && xy[0] <= 1 && xy[1] >= 0 && xy[1] <= 1)) return null;
        JSONObject point = position(id, normalize(xy[0]), normalize(xy[1]));
        if (pen) {
            float orientation = event.getOrientation(index);
            float tilt = event.getAxisValue(MotionEvent.AXIS_TILT, index);
            double horizontal = Math.sin(tilt) * Math.sin(orientation);
            double vertical = -Math.sin(tilt) * Math.cos(orientation);
            double normal = Math.max(0, Math.cos(tilt));
            try {
                point.put("pressure", Math.round(Math.max(0, Math.min(1, event.getPressure(index))) * 10_000));
                point.put("tiltX", Math.round(Math.toDegrees(Math.atan2(horizontal, normal)) * 100));
                point.put("tiltY", Math.round(Math.toDegrees(Math.atan2(vertical, normal)) * 100));
            } catch (JSONException e) {
                throw new IllegalStateException(e);
            }
        }
        return point;
    }

    private static int normalize(double value) {
        return (int) Math.round(Math.max(0, Math.min(1, value)) * 10_000);
    }

    private static JSONObject position(int id, int x, int y) {
        try {
            return new JSONObject().put("id", id).put("x", x).put("y", y);
        } catch (JSONException e) {
            throw new IllegalStateException(e);
        }
    }

    private void sendPoints(int lane, String action, JSONArray points) {
        if (permissions == null || activeCanvas() == 0) return;
        try {
            send.accept(new JSONObject().put("op", "collaborationSurface").put("lane", lane)
                    .put("canvas", activeCanvas()).put("revision", permissions.optLong("revision"))
                    .put("action", action).put("points", points).toString());
        } catch (JSONException e) {
            throw new IllegalStateException(e);
        }
    }
}
