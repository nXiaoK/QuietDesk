package local.quietdesk.mobile.session;

import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.Rect;
import android.graphics.RectF;
import android.os.Bundle;
import android.os.SystemClock;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewGroup;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityNodeProvider;
import local.quietdesk.mobile.R;

final class VirtualMouseView extends View {
    interface Actions {
        boolean move(float x, float y, boolean dragging);
        void button(int button, boolean down);
        void resetClicks();
        void wheel(int horizontal, int vertical);
        void handle(boolean active);
        void close();
    }

    private final Actions actions;
    private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private int pressed = -1;
    private boolean wheelPressed, wheelMoved;
    private int tapLines, wheelX, wheelY;
    private float thumbX, thumbY;
    private final Path cross = new Path();
    private final RectF rail = new RectF();
    private boolean moving;
    private float downRawX;
    private float downRawY;
    private float tipX, tipY, lastRawX, lastRawY;
    private float pushX, pushY;
    private long edgeTime;
    private boolean positioned;
    private boolean touchingHandle, dragged;
    private final AccessibilityNodeProvider accessibility = new AccessibilityNodeProvider() {
        @Override public AccessibilityNodeInfo createAccessibilityNodeInfo(int id) {
            if (id == View.NO_ID) {
                AccessibilityNodeInfo root = AccessibilityNodeInfo.obtain(VirtualMouseView.this);
                onInitializeAccessibilityNodeInfo(root);
                for (int child = 1; child <= 8; child++) root.addChild(VirtualMouseView.this, child);
                return root;
            }
            if (id < 1 || id > 8) return null;
            int label = switch (id) {
                case 1 -> R.string.session_mouse_left;
                case 2 -> R.string.session_mouse_right;
                case 3 -> R.string.session_mouse_middle;
                case 4 -> R.string.session_scroll_up;
                case 5 -> R.string.session_scroll_down;
                case 7 -> R.string.session_scroll_left;
                case 8 -> R.string.session_scroll_right;
                default -> R.string.session_mouse_close;
            };
            int w = bodyWidth(), top = dp(VirtualMouseGeometry.WHEEL_SPACE), h = getHeight() - top;
            Rect rect = switch (id) {
                case 1 -> new Rect(0, top, w / 2, top + Math.round(h * .56f));
                case 2 -> new Rect(w / 2, top, w, top + Math.round(h * .56f));
                case 3 -> new Rect(w * 3 / 8, top + h * 45 / 100, w * 5 / 8, top + h * 67 / 100);
                case 4 -> new Rect(w * 3 / 8, top + h * 6 / 100, w * 5 / 8, top + h * 20 / 100);
                case 5 -> new Rect(w * 3 / 8, top + h * 20 / 100, w * 5 / 8, top + h * 34 / 100);
                case 7 -> new Rect(0, top, w * 3 / 8, top + h / 3);
                case 8 -> new Rect(w * 5 / 8, top, w, top + h / 3);
                default -> closeBounds();
            };
            AccessibilityNodeInfo node = AccessibilityNodeInfo.obtain();
            node.setSource(VirtualMouseView.this, id);
            node.setParent(VirtualMouseView.this);
            node.setPackageName(getContext().getPackageName());
            node.setClassName("android.widget.Button");
            String description = getContext().getString(label);
            node.setContentDescription(id <= 3 ? getContext().getString(R.string.session_virtual_button, description) : description);
            node.setBoundsInParent(rect);
            int[] location = new int[2];
            getLocationOnScreen(location);
            rect.offset(location[0], location[1]);
            node.setBoundsInScreen(rect);
            node.setVisibleToUser(isShown());
            node.setEnabled(isEnabled());
            node.setClickable(true);
            node.addAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_CLICK);
            return node;
        }

        @Override public boolean performAction(int id, int action, Bundle arguments) {
            if (!isEnabled() || !isShown() || action != AccessibilityNodeInfo.ACTION_CLICK || id < 1 || id > 8) return false;
            if (id <= 3) {
                int button = id == 1 ? 0 : id == 2 ? 1 : 2;
                actions.button(button, true);
                actions.button(button, false);
            } else if (id <= 5) {
                actions.wheel(0, id == 4 ? 3 : -3);
            } else if (id >= 7) {
                actions.wheel(id == 7 ? 3 : -3, 0);
            } else {
                actions.close();
            }
            return true;
        }
    };
    private final Runnable repeat = new Runnable() {
        @Override public void run() {
            if (wheelPressed && (wheelX != 0 || wheelY != 0)) {
                actions.wheel(wheelX, wheelY);
                postDelayed(this, 90);
            }
        }
    };
    private final Runnable edgeMotion = new Runnable() {
        @Override public void run() {
            long now = SystemClock.uptimeMillis();
            // Android can deliver the first animation callback in the same frame as
            // ACTION_MOVE. A zero-duration step says nothing about the remote edge.
            if (now == edgeTime) {
                postOnAnimation(this);
                return;
            }
            float seconds = Math.min(40, now - edgeTime) / 1000f;
            edgeTime = 0;
            if (!moving || !isEnabled() || !isShown()) return;
            float density = getResources().getDisplayMetrics().density;
            float dx = VirtualMouseGeometry.speed(pushX, density) * seconds;
            float dy = VirtualMouseGeometry.speed(pushY, density) * seconds;
            if ((dx != 0 || dy != 0) && actions.move(tipX + dx, tipY + dy, pressed >= 0)) {
                edgeTime = now;
                postOnAnimation(this);
            }
        }
    };

    VirtualMouseView(Context context, Actions actions) {
        super(context);
        this.actions = actions;
        setContentDescription(context.getString(R.string.panel_virtual_mouse));
        setFocusable(true);
    }

    @Override public AccessibilityNodeProvider getAccessibilityNodeProvider() {
        return accessibility;
    }

    @Override protected void onDraw(Canvas canvas) {
        super.onDraw(canvas);
        float top = dp(VirtualMouseGeometry.WHEEL_SPACE);
        float w = bodyWidth(), h = getHeight() - top;
        if (wheelPressed) {
            drawWheel(canvas, w / 2, Math.max(top + h * .20f, dp(55) - getY()));
            return;
        }
        paint.setStyle(Paint.Style.FILL);
        paint.setColor(SessionPalette.LABEL);
        paint.setTextSize(SessionWidgets.dp(getContext(), 22));
        paint.setTextAlign(Paint.Align.CENTER);
        Rect close = closeBounds();
        float closeX = close.exactCenterX(), closeY = close.exactCenterY();
        paint.setColor(SessionPalette.TOAST);
        canvas.drawCircle(closeX, closeY, SessionWidgets.dp(getContext(), 12), paint);
        paint.setColor(SessionPalette.LABEL);
        canvas.drawText("×", closeX, closeY - (paint.ascent() + paint.descent()) / 2, paint);
        canvas.save();
        canvas.translate(0, top);
        float divider = h * .56f;
        float stroke = SessionWidgets.dp(getContext(), 2);
        paint.setColor(SessionPalette.MOUSE_FILL);
        paint.setStyle(Paint.Style.FILL);
        Path body = new Path();
        body.addRoundRect(new RectF(stroke, stroke, w - stroke, h - stroke),
                new float[] {w * .37f, w * .37f, w * .37f, w * .37f,
                        w * .43f, w * .43f, w * .43f, w * .43f}, Path.Direction.CW);
        canvas.drawPath(body, paint);
        if (moving && !touchingHandle) {
            canvas.save();
            canvas.clipPath(body);
            paint.setColor(0x853A7BFC);
            if (pressed < 0) canvas.drawRect(0, divider, w, h, paint);
            else canvas.drawRect(pressed == 0 ? 0 : w / 2, 0, pressed == 0 ? w / 2 : w, divider, paint);
            canvas.restore();
        }
        paint.setColor(SessionPalette.MOUSE_LINE);
        paint.setStyle(Paint.Style.STROKE);
        paint.setStrokeWidth(stroke);
        canvas.drawPath(body, paint);
        canvas.drawLine(stroke, divider, w - stroke, divider, paint);
        canvas.drawLine(w / 2, stroke, w / 2, divider, paint);
        drawButton(canvas, w / 2, h * .20f, w * .24f, h * .29f, false);
        drawButton(canvas, w / 2, divider, w * .24f, w * .24f, touchingHandle);
        paint.setColor(SessionPalette.MOUSE_LINE);
        paint.setStyle(Paint.Style.FILL);
        SessionWidgets.triangle(getContext(), canvas, paint, w / 2, h * .20f - SessionWidgets.dp(getContext(), 7), true);
        SessionWidgets.triangle(getContext(), canvas, paint, w / 2, h * .20f + SessionWidgets.dp(getContext(), 7), false);
        paint.setStyle(Paint.Style.STROKE);
        if (touchingHandle) paint.setColor(SessionPalette.LABEL);
        for (int i = -1; i <= 1; i++) {
            float y = divider + i * SessionWidgets.dp(getContext(), 4);
            canvas.drawLine(w / 2 - SessionWidgets.dp(getContext(), 6), y, w / 2 + SessionWidgets.dp(getContext(), 6), y, paint);
        }
        canvas.restore();
    }

    private void drawWheel(Canvas canvas, float cx, float cy) {
        canvas.save();
        canvas.translate(cx, cy);
        float unit = getResources().getDisplayMetrics().density;
        canvas.scale(unit, unit);
        if (cross.isEmpty()) {
            rail.set(-54, -17, 54, 17);
            cross.addRoundRect(rail, 7, 7, Path.Direction.CW);
            Path vertical = new Path();
            rail.set(-17, -54, 17, 54);
            vertical.addRoundRect(rail, 7, 7, Path.Direction.CW);
            cross.op(vertical, Path.Op.UNION);
        }
        paint.setStyle(Paint.Style.FILL);
        paint.setColor(0x90000000);
        canvas.drawPath(cross, paint);
        paint.setStyle(Paint.Style.STROKE);
        paint.setStrokeWidth(1.5f);
        paint.setColor(0xE6FFFFFF);
        canvas.drawPath(cross, paint);
        paint.setColor(0x99FFFFFF);
        paint.setStrokeWidth(1);
        for (int i = 0; i < 4; i++) {
            canvas.drawLine(-3, -41, 0, -46, paint);
            canvas.drawLine(0, -46, 3, -41, paint);
            canvas.drawLine(-3, -41, 3, -41, paint);
            canvas.rotate(90);
        }
        paint.setStyle(Paint.Style.FILL);
        paint.setColor(SessionPalette.ACCENT);
        canvas.drawCircle(thumbX, thumbY, 13, paint);
        paint.setStyle(Paint.Style.STROKE);
        paint.setColor(SessionPalette.LABEL);
        paint.setStrokeWidth(2.5f);
        canvas.drawCircle(thumbX, thumbY, 13, paint);
        canvas.restore();
    }

    private void updateWheel(float dx, float dy) {
        float unit = getResources().getDisplayMetrics().density;
        boolean horizontal = Math.abs(dx) > Math.abs(dy);
        float travel = (horizontal ? dx : dy) / unit;
        if (Math.hypot(dx, dy) > dp(5)) wheelMoved = true;
        travel = Math.abs(travel) > 5 ? Math.max(-38, Math.min(38, travel)) : 0;
        thumbX = horizontal ? travel : 0;
        thumbY = horizontal ? 0 : travel;
        int lines = travel == 0 ? 0 : Math.max(1, Math.round(Math.abs(travel) / 8)) * (travel > 0 ? -1 : 1);
        int x = horizontal ? lines : 0, y = horizontal ? 0 : lines;
        boolean restart = wheelX * x + wheelY * y <= 0;
        wheelX = x;
        wheelY = y;
        if (restart) {
            removeCallbacks(repeat);
            if (lines != 0) repeat.run();
        }
        invalidate();
    }

    private void drawButton(Canvas canvas, float cx, float cy, float width, float height, boolean active) {
        RectF rect = new RectF(cx - width / 2, cy - height / 2, cx + width / 2, cy + height / 2);
        paint.setColor(active ? SessionPalette.ACCENT : SessionPalette.MOUSE_FILL);
        paint.setStyle(Paint.Style.FILL);
        canvas.drawRoundRect(rect, SessionWidgets.dp(getContext(), 8), SessionWidgets.dp(getContext(), 8), paint);
        paint.setStyle(Paint.Style.STROKE);
        paint.setColor(SessionPalette.MOUSE_LINE);
        canvas.drawRoundRect(rect, SessionWidgets.dp(getContext(), 8), SessionWidgets.dp(getContext(), 8), paint);
    }

    private int dp(int value) { return SessionWidgets.dp(getContext(), value); }

    private int bodyWidth() { return dp(VirtualMouseGeometry.BODY_WIDTH); }

    private Rect closeBounds() {
        int top = dp(VirtualMouseGeometry.WHEEL_SPACE - VirtualMouseGeometry.GAP_Y);
        return new Rect(bodyWidth(), top, getWidth(), top + dp(VirtualMouseGeometry.CLOSE_WIDTH));
    }

    private VirtualMouseGeometry area(ViewGroup parent) {
        return new VirtualMouseGeometry(parent.getWidth(), parent.getHeight(), getResources().getDisplayMetrics().density);
    }

    @Override protected void onLayout(boolean changed, int left, int top, int right, int bottom) {
        super.onLayout(changed, left, top, right, bottom);
        positionPointer();
    }

    void positionPointer() {
        if (getVisibility() != VISIBLE || !isEnabled() || positioned || getWidth() == 0 || getHeight() == 0
                || !(getParent() instanceof ViewGroup parent) || parent.getWidth() < 2 || parent.getHeight() < 2) return;
        positioned = true;
        VirtualMouseGeometry limits = area(parent);
        actions.move(limits.right, limits.bottom * .5f, false);
    }

    void project(float[] point) {
        if (getVisibility() != VISIBLE || !(getParent() instanceof ViewGroup parent)) return;
        VirtualMouseGeometry limits = area(parent);
        tipX = Math.min(limits.right, Math.max(0, point[0]));
        tipY = Math.min(limits.bottom, Math.max(0, point[1]));
        setX(tipX + dp(VirtualMouseGeometry.GAP_X));
        setY(tipY + dp(VirtualMouseGeometry.GAP_Y) - dp(VirtualMouseGeometry.WHEEL_SPACE));
    }

    private void advance(float rawX, float rawY) {
        if (!(getParent() instanceof ViewGroup parent)) return;
        if (!dragged && (touchingHandle || pressed >= 0)) {
            if (Math.hypot(rawX - downRawX, rawY - downRawY) <= dp(5)) return;
            dragged = true;
        }
        // Incremental screen deltas remain valid while the view itself is moving and
        // reverse immediately even after a long push against a desktop boundary.
        float dx = rawX - lastRawX, dy = rawY - lastRawY;
        if (dx == 0 && dy == 0) return;
        lastRawX = rawX;
        lastRawY = rawY;
        VirtualMouseGeometry limits = area(parent);
        pushX = VirtualMouseGeometry.pressure(pushX, dx, tipX, limits.right);
        pushY = VirtualMouseGeometry.pressure(pushY, dy, tipY, limits.bottom);
        actions.move(tipX + dx, tipY + dy, pressed >= 0);
        if (Math.max(Math.abs(pushX), Math.abs(pushY)) <= dp(5)) {
            stopEdgeMotion();
        } else if (edgeTime == 0) {
            edgeTime = SystemClock.uptimeMillis();
            postOnAnimation(edgeMotion);
        }
    }

    private void stopEdgeMotion() {
        removeCallbacks(edgeMotion);
        edgeTime = 0;
    }

    boolean interacting() { return moving || wheelPressed; }

    void cancel() {
        actions.resetClicks();
        release();
    }

    private void release() {
        stopEdgeMotion();
        pushX = pushY = 0;
        wheelPressed = wheelMoved = false;
        thumbX = thumbY = 0;
        wheelX = wheelY = 0;
        removeCallbacks(repeat);
        if (pressed >= 0) actions.button(pressed, false);
        pressed = -1;
        moving = false;
        if (touchingHandle) actions.handle(false);
        touchingHandle = dragged = false;
        invalidate();
    }

    @Override public void onVisibilityAggregated(boolean visible) {
        super.onVisibilityAggregated(visible);
        if (!visible) cancel();
    }

    @Override protected void onDetachedFromWindow() {
        cancel();
        super.onDetachedFromWindow();
    }

    @Override public boolean onTouchEvent(MotionEvent event) {
        if (!isEnabled()) return false;
        float top = dp(VirtualMouseGeometry.WHEEL_SPACE);
        float x = event.getX(), y = event.getY() - top;
        float w = bodyWidth(), h = getHeight() - top, divider = h * .56f;
        switch (event.getActionMasked()) {
            case MotionEvent.ACTION_DOWN:
                downRawX = lastRawX = event.getRawX();
                downRawY = lastRawY = event.getRawY();
                if (closeBounds().contains((int) x, (int) event.getY())) {
                    actions.close();
                } else if (x >= w || y < 0) {
                    return false;
                } else if (Math.abs(x - w / 2) < w * .12f && y > h * .06f && y < h * .34f) {
                    wheelPressed = true;
                    tapLines = y < h * .20f ? 3 : -3;
                } else if (Math.abs(x - w / 2) < w * .12f && Math.abs(y - divider) < w * .12f) {
                    touchingHandle = moving = true;
                    actions.handle(true);
                } else if (y < divider) {
                    pressed = x < w / 2 ? 0 : 1;
                    actions.button(pressed, true);
                    moving = true;
                } else {
                    moving = true;
                }
                invalidate();
                return true;
            case MotionEvent.ACTION_POINTER_DOWN:
                cancel();
                return true;
            case MotionEvent.ACTION_MOVE:
                if (wheelPressed) {
                    updateWheel(event.getRawX() - downRawX, event.getRawY() - downRawY);
                } else if (moving) {
                    advance(event.getRawX(), event.getRawY());
                }
                return true;
            case MotionEvent.ACTION_UP:
                if (moving) advance(event.getRawX(), event.getRawY());
                if (wheelPressed && !wheelMoved
                        && Math.hypot(event.getRawX() - downRawX, event.getRawY() - downRawY) <= dp(5)) {
                    actions.wheel(0, tapLines);
                } else if (touchingHandle && !dragged
                        && Math.hypot(event.getRawX() - downRawX, event.getRawY() - downRawY) <= dp(5)) {
                    actions.button(2, true);
                    actions.button(2, false);
                }
                release();
                return true;
            case MotionEvent.ACTION_CANCEL:
                cancel();
                return true;
            default:
                return true;
        }
    }
}
