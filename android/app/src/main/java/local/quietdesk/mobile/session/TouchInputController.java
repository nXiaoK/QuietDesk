package local.quietdesk.mobile.session;

import android.content.Context;
import android.graphics.Insets;
import android.os.SystemClock;
import android.view.GestureDetector;
import android.view.HapticFeedbackConstants;
import android.view.InputDevice;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewConfiguration;
import local.quietdesk.mobile.core.NativeBridge;
import org.json.JSONObject;

/**
 * Translates mobile multi-touch gestures (Trackpad mode & Direct Touch mode), local pinch-zoom (1x..5x),
 * and physical Bluetooth/USB mouse events (including Android Pointer Capture) into `RemoteInput` commands.
 */
public final class TouchInputController implements PointerControlsView.ButtonActions {
    public static final int MODE_TRACKPAD = 0;
    public static final int MODE_DIRECT_TOUCH = 1;

    public interface Callback {
        long sessionHandle();

        boolean canInjectControl();

        long activeModifierFlags();

        void consumeOneShotModifiers();

        int remoteWidth();

        int remoteHeight();

        boolean supportsRelativeMouse();

        void onZoomChanged(float scale);

        default void onVirtualMouseProjection(float[] tip) {}

        void onDragChanged(boolean dragging);
    }

    private final View stageView;
    private final View zoomContainer;
    private final CursorOverlayView cursorView;
    private final Callback callback;
    private final GestureDetector singleFingerDetector;
    private final int touchSlop;
    private Insets systemGestures = Insets.NONE;
    private final int[] stageOrigin = new int[2];

    private enum MultiTouch { PENDING, ZOOM, PAN, SCROLL }
    private static final float MIN_ZOOM = 1.0f;
    private static final float MAX_ZOOM = 5.0f;

    private int touchMode = MODE_DIRECT_TOUCH;
    private float zoomScale = 1.0f;
    private float panOffsetX = 0f;
    private float panOffsetY = 0f;

    private float downX;
    private float downY;
    private boolean touchActive;
    private boolean suppressSingleFinger;
    private boolean singleFingerScrolling;
    private boolean directMouseExpanded;
    private boolean physicalMouseActive;
    private boolean moved;
    private float lastTouchX;
    private float lastTouchY;
    private MultiTouch multiTouch = MultiTouch.PENDING;
    private float startMidX;
    private float startMidY;
    private float startSpan;
    private float lastSpan;
    private float maxMultiTravel;
    private long multiDownTimeMs;
    private boolean longPressDragging;
    private int mouseButtonsMask;
    private final int[] heldClicks = {1, 1, 1};
    private final MouseClicks mouseClicks = new MouseClicks();
    private boolean pointerCaptured;

    // Compare positions in remote pixels so zoom, letterboxing and display density don't
    // change which clicks belong together. Each press has one matching release.
    static final class MouseClicks {
        private int button = -1, count;
        private double x, y;
        private long time;

        int press(int next, double px, double py, long now) {
            boolean repeats = next == button && now >= time && now - time <= ViewConfiguration.getDoubleTapTimeout()
                    && Math.hypot(px - x, py - y) <= 12;
            count = repeats ? Math.min(3, count + 1) : 1;
            button = next;
            x = px;
            y = py;
            time = now;
            return count;
        }

        void reset() { button = -1; }
    }

    public TouchInputController(Context context, View stageView, View zoomContainer, CursorOverlayView cursorView, Callback callback) {
        this.stageView = stageView;
        this.zoomContainer = zoomContainer;
        this.cursorView = cursorView;
        this.callback = callback;

        this.touchSlop = ViewConfiguration.get(context).getScaledTouchSlop();

        this.singleFingerDetector = new GestureDetector(context, new GestureDetector.SimpleOnGestureListener() {
            @Override
            public boolean onSingleTapConfirmed(MotionEvent event) {
                return tap(event, 1);
            }

            @Override
            public boolean onDoubleTap(MotionEvent event) {
                return tap(event, 2);
            }

            @Override
            public void onLongPress(MotionEvent event) {
                if (!callback.canInjectControl() || !touchActive || suppressSingleFinger || moved) {
                    return;
                }
                if (touchMode == MODE_DIRECT_TOUCH && !placeCursor(event.getX(), event.getY(), true)) {
                    return;
                }
                stageView.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
                beginDrag();
            }
        });

        stageView.setOnCapturedPointerListener((v, event) -> handleCapturedPointer(event));
    }

    public int getTouchMode() {
        return touchMode;
    }

    public void setTouchMode(int mode) {
        cancelInteractions();
        touchMode = mode;
        updateCursorVisibility();
    }

    public void setDirectMouseExpanded(boolean expanded) {
        boolean changed = directMouseExpanded != expanded;
        directMouseExpanded = expanded;
        if (changed) applyZoomTransform();
        updateCursorVisibility();
    }

    public void updateCursorVisibility() {
        cursorView.setCursorVisible(callback.canInjectControl()
                && (touchMode == MODE_TRACKPAD || directMouseExpanded || physicalMouseActive));
    }

    public void updateHostPosition(double x, double y) {
        if (touchMode == MODE_DIRECT_TOUCH && !touchActive && mouseButtonsMask == 0) {
            cursorView.setCursorPosition(x, y);
            if (directMouseExpanded) applyZoomTransform();
        }
    }

    public void clickMouseButton(int button) {
        if (callback.canInjectControl()) {
            sendClick(button, registerClick(button));
        }
    }

    private int registerClick(int button) {
        return mouseClicks.press(button, cursorView.getNormX() * callback.remoteWidth(),
                cursorView.getNormY() * callback.remoteHeight(), SystemClock.uptimeMillis());
    }

    void resetMouseClicks() { mouseClicks.reset(); }

    boolean movePointerToStagePoint(float x, float y, boolean dragging) {
        if (!callback.canInjectControl() || !directMouseExpanded || touchMode != MODE_DIRECT_TOUCH
                || cursorView.getWidth() < 2 || cursorView.getHeight() < 2) return false;
        double oldX = cursorView.getNormX(), oldY = cursorView.getNormY();
        placeCursor(x, y, false);
        if (Math.abs(cursorView.getNormX() - oldX) < 1e-7 && Math.abs(cursorView.getNormY() - oldY) < 1e-7) return false;
        sendPointerMotion(dragging, 0, 0, false);
        return true;
    }

    float[] cursorStagePoint() {
        return stagePoint((float) cursorView.getNormX(), (float) cursorView.getNormY());
    }

    private float[] stagePoint(float nx, float ny) {
        float cx = stageView.getWidth() * .5f;
        float cy = stageView.getHeight() * .5f;
        return new float[] {
                (cursorView.getLeft() + nx * cursorView.getWidth() - cx) * zoomScale + cx + panOffsetX,
                (cursorView.getTop() + ny * cursorView.getHeight() - cy) * zoomScale + cy + panOffsetY
        };
    }

    public void setMouseButtonDown(int button, boolean down) {
        int mask = switch (button) {
            case 0 -> MotionEvent.BUTTON_PRIMARY;
            case 1 -> MotionEvent.BUTTON_SECONDARY;
            case 2 -> MotionEvent.BUTTON_TERTIARY;
            default -> 0;
        };
        if (mask != 0 && callback.canInjectControl()) {
            if (down && (mouseButtonsMask & mask) == 0) heldClicks[button] = registerClick(button);
            syncMouseButtons(down ? mouseButtonsMask | mask : mouseButtonsMask & ~mask);
        }
    }

    @Override public void moveHeldButton(float dx, float dy) {
        if (!callback.canInjectControl() || touchMode != MODE_TRACKPAD || mouseButtonsMask == 0) return;
        moveTrackpad(dx / zoomScale, dy / zoomScale, true);
    }

    private void moveTrackpad(float dx, float dy, boolean dragging) {
        double nx = dx / Math.max(1, cursorView.getWidth());
        double ny = dy / Math.max(1, cursorView.getHeight());
        cursorView.setCursorPosition(cursorView.getNormX() + nx, cursorView.getNormY() + ny);
        sendPointerMotion(dragging, nx * callback.remoteWidth(), ny * callback.remoteHeight(), false);
    }

    public void rollMouseWheel(int lines) {
        rollMouseWheel(0, lines);
    }

    public void rollMouseWheel(int horizontal, int vertical) {
        if (callback.canInjectControl()) {
            sendWheelScroll(horizontal * 12.0, vertical * 12.0, horizontal, vertical);
        }
    }

    public float getZoomScale() {
        return zoomScale;
    }

    public void resetZoom() {
        zoomScale = MIN_ZOOM;
        panOffsetX = 0f;
        panOffsetY = 0f;
        applyZoomTransform();
        callback.onZoomChanged(zoomScale);
    }

    private int previousWidth, previousHeight;

    public void onStageLayoutChanged() {
        int width = cursorView.getWidth(), height = cursorView.getHeight();
        if (width < 2 || height < 2) return;
        if (previousWidth > 1 && previousHeight > 1) {
            panOffsetX *= (float) width / previousWidth;
            panOffsetY *= (float) height / previousHeight;
        }
        previousWidth = width;
        previousHeight = height;
        applyZoomTransform();
    }

    public void releasePointerCaptureIfHeld() {
        if (pointerCaptured) {
            pointerCaptured = false;
            stageView.releasePointerCapture();
        }
    }

    public void cancelInteractions() {
        mouseClicks.reset();
        suppressSingleFinger = true;
        cancelTapRecognition();
        finishMultiTouch(true);
        finishSingleFingerScroll(true);
        endDrag();
        touchActive = false;
        if (mouseButtonsMask != 0) {
            syncMouseButtons(0);
        }
    }

    private boolean tap(MotionEvent event, int clicks) {
        if (!callback.canInjectControl() || suppressSingleFinger) {
            return false;
        }
        if (touchMode == MODE_DIRECT_TOUCH && !placeCursor(event.getX(), event.getY(), true)) {
            return false;
        }
        sendClick(0, clicks);
        return true;
    }

    public boolean onTouchEvent(MotionEvent event) {
        if (event.getActionMasked() == MotionEvent.ACTION_DOWN) mouseClicks.reset();
        if (isMouseSource(event)) {
            return handleMouseTouchOrButton(event);
        }
        if (physicalMouseActive) {
            physicalMouseActive = false;
            updateCursorVisibility();
        }
        int action = event.getActionMasked();
        if (action == MotionEvent.ACTION_DOWN) {
            touchActive = true;
            suppressSingleFinger = false;
            moved = false;
            lastTouchX = downX = event.getX();
            lastTouchY = downY = event.getY();
        } else if (action == MotionEvent.ACTION_POINTER_DOWN) {
            cancelTapRecognition();
            endDrag();
            finishSingleFingerScroll(true);
            if (event.getPointerCount() == 2 && !suppressSingleFinger) {
                startMultiTouch(event);
            } else {
                maxMultiTravel = Float.POSITIVE_INFINITY;
            }
            suppressSingleFinger = true;
        } else if (action == MotionEvent.ACTION_MOVE) {
            if (event.getPointerCount() == 2) {
                moveMultiTouch(event);
            } else if (!suppressSingleFinger) {
                moveSingleFinger(event);
            }
        } else if (action == MotionEvent.ACTION_POINTER_UP && event.getPointerCount() == 2) {
            maybeClickWithTwoFingers(event);
            finishMultiTouch(false);
        } else if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL) {
            touchActive = false;
            finishMultiTouch(action == MotionEvent.ACTION_CANCEL);
            endDrag();
            finishSingleFingerScroll(action == MotionEvent.ACTION_CANCEL);
        }

        if (!suppressSingleFinger) {
            singleFingerDetector.onTouchEvent(event);
        }
        return true;
    }

    private void cancelTapRecognition() {
        long now = SystemClock.uptimeMillis();
        MotionEvent cancel = MotionEvent.obtain(now, now, MotionEvent.ACTION_CANCEL, 0, 0, 0);
        singleFingerDetector.onTouchEvent(cancel);
        cancel.recycle();
    }

    private void beginDrag() {
        if (!longPressDragging) {
            longPressDragging = true;
            sendButton(true, 0, 1);
            callback.onDragChanged(true);
        }
    }

    private void endDrag() {
        if (longPressDragging) {
            longPressDragging = false;
            if (callback.canInjectControl()) {
                sendButton(false, 0, 1);
            }
            callback.onDragChanged(false);
        }
    }

    void setSystemGestures(Insets insets) { systemGestures = insets; }

    enum EdgeMotion { PENDING, SYSTEM, REMOTE }

    EdgeMotion edgeMotion(float x, float y, float dx, float dy) {
        if (systemGestures.equals(Insets.NONE)) return EdgeMotion.REMOTE;
        View window = stageView.getRootView();
        stageView.getLocationInWindow(stageOrigin);
        x += stageOrigin[0];
        y += stageOrigin[1];
        int width = window.getWidth(), height = window.getHeight();
        if (x >= systemGestures.left && x < width - systemGestures.right
                && y >= systemGestures.top && y < height - systemGestures.bottom) return EdgeMotion.REMOTE;
        if (Math.hypot(dx, dy) < touchSlop) return EdgeMotion.PENDING;
        return systemSwipe(systemGestures, width, height, x, y, dx, dy) ? EdgeMotion.SYSTEM : EdgeMotion.REMOTE;
    }

    // Gesture insets are window-relative. A cutout, dock or keyboard may already sit between
    // the stage and the physical edge. Only an inward swipe competes with system navigation.
    static boolean systemSwipe(Insets edges, int width, int height, float x, float y, float dx, float dy) {
        if (Math.abs(dx) > Math.abs(dy)) {
            return dx > 0 ? x < edges.left : x >= width - edges.right;
        }
        return dy > 0 ? y < edges.top : y >= height - edges.bottom;
    }

    private void moveSingleFinger(MotionEvent event) {
        float x = event.getX();
        float y = event.getY();
        if (!moved && !longPressDragging) {
            if (Math.hypot(x - downX, y - downY) < touchSlop) return;
            if (mouseButtonsMask == 0 && event.getToolType(0) == MotionEvent.TOOL_TYPE_FINGER
                    && edgeMotion(downX, downY, x - downX, y - downY) == EdgeMotion.SYSTEM) {
                cancelTapRecognition();
                suppressSingleFinger = true;
                return;
            }
        }
        moved = true;
        float dx = (x - lastTouchX) / zoomScale;
        float dy = (y - lastTouchY) / zoomScale;
        lastTouchX = x;
        lastTouchY = y;

        if (touchMode == MODE_TRACKPAD) {
            if (!callback.canInjectControl()) {
                return;
            }
            moveTrackpad(dx, dy, longPressDragging || mouseButtonsMask != 0);
        } else if (longPressDragging) {
            if (callback.canInjectControl()) {
                placeCursor(x, y, false);
                sendPointerMotion(true, 0, 0, false);
            }
        } else if (zoomScale > 1.01f) {
            // 屏幕触控下单指滑动只调整显示：画面已放大时平移显示区域，否则滚动远端内容；拖动由长按后移动完成。
            panOffsetX += dx * zoomScale;
            panOffsetY += dy * zoomScale;
            applyZoomTransform();
        } else if (callback.canInjectControl()) {
            if (!singleFingerScrolling) {
                singleFingerScrolling = true;
                sendScroll(0, 0, 1);
            }
            sendScroll(dx * 1.6, dy * 1.6, 2);
        }
    }

    private void finishSingleFingerScroll(boolean cancelled) {
        if (singleFingerScrolling) {
            singleFingerScrolling = false;
            if (callback.canInjectControl()) {
                sendScroll(0, 0, cancelled ? 8 : 4);
            }
        }
    }

    private static float midpoint(float first, float second) {
        return (first + second) * 0.5f;
    }

    private static float span(MotionEvent event) {
        return (float) Math.hypot(event.getX(0) - event.getX(1), event.getY(0) - event.getY(1));
    }

    private void startMultiTouch(MotionEvent event) {
        multiTouch = MultiTouch.PENDING;
        startMidX = lastTouchX = midpoint(event.getX(0), event.getX(1));
        startMidY = lastTouchY = midpoint(event.getY(0), event.getY(1));
        startSpan = lastSpan = span(event);
        multiDownTimeMs = event.getEventTime();
        maxMultiTravel = 0;
    }

    private void moveMultiTouch(MotionEvent event) {
        if (maxMultiTravel == Float.POSITIVE_INFINITY) {
            return;
        }
        float midX = midpoint(event.getX(0), event.getX(1));
        float midY = midpoint(event.getY(0), event.getY(1));
        float currentSpan = span(event);
        float spanChange = Math.abs(currentSpan - startSpan);
        float travel = (float) Math.hypot(midX - startMidX, midY - startMidY);
        maxMultiTravel = Math.max(maxMultiTravel, Math.max(travel, spanChange));
        if (multiTouch == MultiTouch.PENDING) {
            if (spanChange > touchSlop && spanChange >= travel) {
                multiTouch = MultiTouch.ZOOM;
            } else if (travel > touchSlop) {
                multiTouch = zoomScale > 1.01f && touchMode == MODE_DIRECT_TOUCH
                        ? MultiTouch.PAN : MultiTouch.SCROLL;
                if (multiTouch == MultiTouch.SCROLL && callback.canInjectControl()) {
                    sendScroll(0, 0, 1);
                }
            } else {
                return;
            }
        }

        float dx = midX - lastTouchX;
        float dy = midY - lastTouchY;
        switch (multiTouch) {
            case ZOOM -> applyPinch(midX, midY, currentSpan);
            case PAN -> {
                panOffsetX += dx;
                panOffsetY += dy;
                applyZoomTransform();
            }
            case SCROLL -> {
                if (callback.canInjectControl()) {
                    sendScroll(dx * 1.6, dy * 1.6, 2);
                }
            }
            default -> {}
        }
        lastTouchX = midX;
        lastTouchY = midY;
        lastSpan = currentSpan;
    }

    private void applyPinch(float x, float y, float currentSpan) {
        float next = Math.max(MIN_ZOOM, Math.min(MAX_ZOOM, zoomScale * currentSpan / Math.max(1f, lastSpan)));
        if (next <= MIN_ZOOM) {
            panOffsetX = 0f;
            panOffsetY = 0f;
        } else {
            float ratio = next / zoomScale;
            float centerX = stageView.getWidth() * 0.5f;
            float centerY = stageView.getHeight() * 0.5f;
            panOffsetX = x - centerX - (lastTouchX - centerX - panOffsetX) * ratio;
            panOffsetY = y - centerY - (lastTouchY - centerY - panOffsetY) * ratio;
        }
        zoomScale = next;
        applyZoomTransform();
        callback.onZoomChanged(zoomScale);
    }

    private void maybeClickWithTwoFingers(MotionEvent event) {
        if (multiTouch != MultiTouch.PENDING || maxMultiTravel >= touchSlop
                || Math.abs(span(event) - startSpan) >= touchSlop || !callback.canInjectControl()
                || event.getEventTime() - multiDownTimeMs >= 280) {
            return;
        }
        float x = midpoint(event.getX(0), event.getX(1));
        float y = midpoint(event.getY(0), event.getY(1));
        if (Math.hypot(x - startMidX, y - startMidY) >= touchSlop
                || (touchMode == MODE_DIRECT_TOUCH && !placeCursor(x, y, true))) {
            return;
        }
        stageView.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP);
        sendClick(1, 1);
    }

    private void finishMultiTouch(boolean cancelled) {
        if (multiTouch == MultiTouch.SCROLL && callback.canInjectControl()) {
            sendScroll(0, 0, cancelled ? 8 : 4);
        }
        multiTouch = MultiTouch.PENDING;
    }

    public boolean onGenericMotionEvent(MotionEvent event) {
        if (!isMouseSource(event) || !callback.canInjectControl()) {
            return false;
        }
        physicalMouseActive = true;
        updateCursorVisibility();
        int action = event.getActionMasked();
        if (action == MotionEvent.ACTION_HOVER_MOVE) {
            placeCursor(event.getX(), event.getY(), false);
            sendPointerMotion(false, 0, 0, false);
            return true;
        } else if (action == MotionEvent.ACTION_SCROLL) {
            float vScroll = event.getAxisValue(MotionEvent.AXIS_VSCROLL);
            float hScroll = event.getAxisValue(MotionEvent.AXIS_HSCROLL);
            sendWheelScroll(hScroll * 36.0, vScroll * 36.0, hScroll * 3.0, vScroll * 3.0);
            return true;
        }
        return false;
    }

    private boolean handleMouseTouchOrButton(MotionEvent event) {
        if (!callback.canInjectControl()) {
            return false;
        }
        physicalMouseActive = true;
        updateCursorVisibility();
        if (callback.supportsRelativeMouse() && !pointerCaptured && stageView.hasWindowFocus()) {
            stageView.requestPointerCapture();
            pointerCaptured = true;
        }
        placeCursor(event.getX(), event.getY(), false);

        int buttons = event.getButtonState();
        syncMouseButtons(buttons);
        if (event.getActionMasked() == MotionEvent.ACTION_MOVE) {
            sendPointerMotion(buttons != 0, 0, 0, false);
        }
        return true;
    }

    private boolean handleCapturedPointer(MotionEvent event) {
        if (!callback.canInjectControl()) {
            return false;
        }
        int action = event.getActionMasked();
        if (action == MotionEvent.ACTION_SCROLL) {
            float vScroll = event.getAxisValue(MotionEvent.AXIS_VSCROLL);
            float hScroll = event.getAxisValue(MotionEvent.AXIS_HSCROLL);
            sendWheelScroll(hScroll * 36.0, vScroll * 36.0, hScroll * 3.0, vScroll * 3.0);
            return true;
        }
        syncMouseButtons(event.getButtonState());
        float dx = event.getX();
        float dy = event.getY();
        if (dx != 0f || dy != 0f) {
            double nx = cursorView.getNormX() + dx / Math.max(320.0, callback.remoteWidth());
            double ny = cursorView.getNormY() + dy / Math.max(240.0, callback.remoteHeight());
            cursorView.setCursorPosition(nx, ny);
            if (directMouseExpanded) applyZoomTransform();
            sendPointerMotion(mouseButtonsMask != 0, dx, dy, callback.supportsRelativeMouse());
        }
        return true;
    }

    private void syncMouseButtons(int buttons) {
        int changed = buttons ^ mouseButtonsMask;
        mouseButtonsMask = buttons;
        if ((changed & MotionEvent.BUTTON_PRIMARY) != 0) {
            sendMouseButton((buttons & MotionEvent.BUTTON_PRIMARY) != 0, 0);
        }
        if ((changed & MotionEvent.BUTTON_SECONDARY) != 0) {
            sendMouseButton((buttons & MotionEvent.BUTTON_SECONDARY) != 0, 1);
        }
        if ((changed & MotionEvent.BUTTON_TERTIARY) != 0) {
            sendMouseButton((buttons & MotionEvent.BUTTON_TERTIARY) != 0, 2);
        }
    }

    private void sendMouseButton(boolean down, int button) {
        sendButton(down, button, heldClicks[button]);
        if (!down) heldClicks[button] = 1;
    }

    private static boolean isMouseSource(MotionEvent event) {
        int src = event.getSource();
        return (src & InputDevice.SOURCE_MOUSE) == InputDevice.SOURCE_MOUSE
                || (src & InputDevice.SOURCE_MOUSE_RELATIVE) == InputDevice.SOURCE_MOUSE_RELATIVE;
    }

    private void applyZoomTransform() {
        int width = stageView.getWidth(), height = stageView.getHeight();
        float videoWidth = cursorView.getWidth() * zoomScale, videoHeight = cursorView.getHeight() * zoomScale;
        if (directMouseExpanded) {
            VirtualMouseGeometry area = new VirtualMouseGeometry(width, height, stageView.getResources().getDisplayMetrics().density);
            float left = (cursorView.getLeft() - width * .5f) * zoomScale + width * .5f;
            float top = (cursorView.getTop() - height * .5f) * zoomScale + height * .5f;
            panOffsetX = VirtualMouseGeometry.reveal(panOffsetX, left, videoWidth, area.right, cursorView.getNormX());
            panOffsetY = VirtualMouseGeometry.reveal(panOffsetY, top, videoHeight, area.bottom, cursorView.getNormY());
        } else {
            float maxPanX = Math.max(0f, (videoWidth - width) * .5f);
            float maxPanY = Math.max(0f, (videoHeight - height) * .5f);
            panOffsetX = Math.max(-maxPanX, Math.min(maxPanX, panOffsetX));
            panOffsetY = Math.max(-maxPanY, Math.min(maxPanY, panOffsetY));
        }
        zoomContainer.setScaleX(zoomScale);
        zoomContainer.setScaleY(zoomScale);
        zoomContainer.setTranslationX(panOffsetX);
        zoomContainer.setTranslationY(panOffsetY);
        cursorView.setVirtualZoom(directMouseExpanded ? zoomScale : 0);
        if (directMouseExpanded) callback.onVirtualMouseProjection(cursorStagePoint());
    }

    double[] viewToNormalized(float viewX, float viewY) {
        float cx = stageView.getWidth() * 0.5f;
        float cy = stageView.getHeight() * 0.5f;
        float unzoomedX = (viewX - panOffsetX - cx) / zoomScale + cx;
        float unzoomedY = (viewY - panOffsetY - cy) / zoomScale + cy;

        int left = cursorView.getLeft();
        int top = cursorView.getTop();
        int w = Math.max(1, cursorView.getWidth());
        int h = Math.max(1, cursorView.getHeight());
        return new double[] {(unzoomedX - left) / w, (unzoomedY - top) / h};
    }

    private boolean placeCursor(float x, float y, boolean requirePicture) {
        double[] position = viewToNormalized(x, y);
        if (requirePicture && (cursorView.getWidth() < 2 || cursorView.getHeight() < 2
                || position[0] < 0 || position[0] > 1 || position[1] < 0 || position[1] > 1)) {
            return false;
        }
        cursorView.setCursorPosition(position[0], position[1]);
        if (directMouseExpanded) applyZoomTransform();
        return true;
    }

    private void sendPointerMotion(boolean dragging, double pointerDx, double pointerDy, boolean relative) {
        mouseClicks.reset();
        long handle = callback.sessionHandle();
        if (handle == 0) {
            return;
        }
        try {
            JSONObject inp = baseInput(dragging ? "drag" : "move");
            if (dragging && (mouseButtonsMask & MotionEvent.BUTTON_SECONDARY) != 0) {
                inp.put("button", 1);
            } else if (dragging && (mouseButtonsMask & MotionEvent.BUTTON_TERTIARY) != 0) {
                inp.put("button", 2);
            }
            if (pointerDx != 0 || pointerDy != 0 || relative) {
                inp.put("pointerDeltaX", Math.max(-10000.0, Math.min(10000.0, pointerDx)));
                inp.put("pointerDeltaY", Math.max(-10000.0, Math.min(10000.0, pointerDy)));
            }
            if (relative) {
                inp.put("relativeMouse", true);
            }
            JSONObject cmd = new JSONObject();
            cmd.put("op", "input");
            cmd.put("input", inp);
            NativeBridge.viewerCommand(handle, cmd.toString());
        } catch (Exception ignored) {
        }
    }

    private void sendButton(boolean down, int button, int clicks) {
        long handle = callback.sessionHandle();
        if (handle == 0) {
            return;
        }
        try {
            JSONObject inp = baseInput(down ? "down" : "up");
            inp.put("button", button);
            inp.put("clicks", clicks);
            JSONObject cmd = new JSONObject();
            cmd.put("op", "flushPointer");
            cmd.put("input", inp);
            NativeBridge.viewerCommand(handle, cmd.toString());
            if (!down) {
                callback.consumeOneShotModifiers();
            }
        } catch (Exception ignored) {
        }
    }

    private void sendClick(int button, int clicks) {
        sendButton(true, button, clicks);
        sendButton(false, button, clicks);
    }

    private void sendScroll(double dx, double dy, int scrollPhase) {
        long handle = callback.sessionHandle();
        if (handle == 0) {
            return;
        }
        try {
            JSONObject inp = baseInput("scroll");
            inp.put("deltaX", Math.max(-3000.0, Math.min(3000.0, dx)));
            inp.put("deltaY", Math.max(-3000.0, Math.min(3000.0, dy)));
            inp.put("scrollPhase", scrollPhase);
            JSONObject cmd = new JSONObject();
            cmd.put("op", scrollPhase == 2 ? "input" : "flushPointer");
            cmd.put("input", inp);
            NativeBridge.viewerCommand(handle, cmd.toString());
        } catch (Exception ignored) {
        }
    }

    private void sendWheelScroll(double dx, double dy, double lineDx, double lineDy) {
        mouseClicks.reset();
        long handle = callback.sessionHandle();
        if (handle == 0) {
            return;
        }
        try {
            JSONObject inp = baseInput("scroll");
            inp.put("deltaX", Math.max(-3000.0, Math.min(3000.0, dx)));
            inp.put("deltaY", Math.max(-3000.0, Math.min(3000.0, dy)));
            inp.put("lineDeltaX", Math.max(-250.0, Math.min(250.0, lineDx)));
            inp.put("lineDeltaY", Math.max(-250.0, Math.min(250.0, lineDy)));
            JSONObject cmd = new JSONObject();
            cmd.put("op", "input");
            cmd.put("input", inp);
            NativeBridge.viewerCommand(handle, cmd.toString());
        } catch (Exception ignored) {
        }
    }

    private JSONObject baseInput(String kind) throws Exception {
        JSONObject inp = new JSONObject();
        inp.put("kind", kind);
        inp.put("x", cursorView.getNormX());
        inp.put("y", cursorView.getNormY());
        inp.put("button", 0);
        inp.put("keyCode", 0);
        inp.put("flags", callback.activeModifierFlags());
        inp.put("deltaX", 0.0);
        inp.put("deltaY", 0.0);
        inp.put("clicks", 1);
        inp.put("isRepeat", false);
        return inp;
    }
}
