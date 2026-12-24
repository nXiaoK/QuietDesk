package local.quietdesk.mobile.session;

import android.content.Context;
import android.content.res.Configuration;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.RectF;
import android.graphics.drawable.InsetDrawable;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.View;
import android.widget.FrameLayout;
import android.widget.ImageView;
import java.util.function.IntConsumer;
import local.quietdesk.mobile.R;

final class PointerControlsView extends FrameLayout {
    interface ButtonActions {
        void clickMouseButton(int button);
        void setMouseButtonDown(int button, boolean down);
        void moveHeldButton(float dx, float dy);
    }

    private final Disc left;
    private final Disc right;
    private final Disc middle;
    private final ImageView launcher;
    private final Wheel wheel;
    private int pictureHeight;

    PointerControlsView(Context context, ButtonActions buttons, IntConsumer scroll, Runnable expandMouse) {
        super(context);
        left = new Disc(context, 0, buttons);
        right = new Disc(context, 1, buttons);
        middle = new Disc(context, 2, buttons);
        launcher = SessionWidgets.icon(context, R.drawable.qd_session_mouse, SessionPalette.LABEL);
        launcher.setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_YES);
        launcher.setContentDescription(context.getString(R.string.session_mouse_expand));
        launcher.setBackground(new InsetDrawable(SessionWidgets.shape(context, SessionPalette.LAUNCHER, 20), SessionWidgets.dp(context, 4)));
        int padding = SessionWidgets.dp(context, 12);
        launcher.setPadding(padding, padding, padding, padding);
        launcher.setOnClickListener(v -> expandMouse.run());
        wheel = new Wheel(context, scroll);
        int size = SessionWidgets.dp(context, 52);
        addView(left, new FrameLayout.LayoutParams(size, size));
        addView(right, new FrameLayout.LayoutParams(size, size));
        int sideSize = SessionWidgets.dp(context, 48);
        addView(middle, new FrameLayout.LayoutParams(sideSize, sideSize));
        addView(launcher, new FrameLayout.LayoutParams(sideSize, sideSize));
        addView(wheel, new FrameLayout.LayoutParams(sideSize, SessionWidgets.dp(context, 118)));
    }

    void cancel() {
        left.release();
        right.release();
        middle.release();
        wheel.reset();
    }

    void setMode(boolean direct, boolean showVirtualMouse) {
        int buttons = direct ? GONE : VISIBLE;
        left.setVisibility(buttons);
        right.setVisibility(buttons);
        middle.setVisibility(buttons);
        wheel.setVisibility(buttons);
        launcher.setVisibility(direct && showVirtualMouse ? VISIBLE : GONE);
    }

    void setPictureHeight(int height) {
        if (pictureHeight == height) return;
        pictureHeight = height;
        positionSideControls();
    }

    // Use empty space below a wide desktop before covering its Dock with a local control.
    private void positionSideControls() {
        int height = getHeight();
        boolean portrait = getResources().getConfiguration().orientation == Configuration.ORIENTATION_PORTRAIT;
        int pictureBottom = (height + pictureHeight + 1) / 2;
        int gap = SessionWidgets.dp(getContext(), 12);
        int center = Math.round(height * .62f);
        int button = launcher.getLayoutParams().height, track = wheel.getLayoutParams().height;
        boolean room = portrait && pictureHeight > 0 && height - pictureBottom >= button + 2 * gap;
        launcher.setTranslationY(room ? Math.max(0, pictureBottom + gap + button / 2 - center) : 0);
        int reserve = SessionWidgets.dp(getContext(), 72); // Lower mouse buttons and their margin.
        float shift = room && height - pictureBottom >= track + reserve + 2 * gap
                ? Math.max(0, pictureBottom + gap + track / 2 - center) : 0;
        middle.setTranslationY(shift);
        wheel.setTranslationY(shift);
    }

    @Override protected void onSizeChanged(int w, int h, int oldw, int oldh) {
        super.onSizeChanged(w, h, oldw, oldh);
        int size = SessionWidgets.dp(getContext(), 52);
        int gap = SessionWidgets.dp(getContext(), 22);
        int bottom = SessionWidgets.dp(getContext(), 20);
        left.setLayoutParams(position(size, size, Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL, -(size + gap) / 2, 0, bottom));
        right.setLayoutParams(position(size, size, Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL, (size + gap) / 2, 0, bottom));
        int center = Math.round(h * (getResources().getConfiguration().orientation == Configuration.ORIENTATION_LANDSCAPE ? .50f : .62f));
        int mid = SessionWidgets.dp(getContext(), 48);
        FrameLayout.LayoutParams midParams = new FrameLayout.LayoutParams(mid, mid, Gravity.TOP | Gravity.END);
        midParams.rightMargin = SessionWidgets.dp(getContext(), 54);
        midParams.topMargin = center - mid / 2;
        middle.setLayoutParams(midParams);
        FrameLayout.LayoutParams launchParams = new FrameLayout.LayoutParams(midParams);
        launchParams.rightMargin = SessionWidgets.dp(getContext(), 1);
        launcher.setLayoutParams(launchParams);
        int trackHeight = SessionWidgets.dp(getContext(), 118);
        FrameLayout.LayoutParams wheelParams = new FrameLayout.LayoutParams(SessionWidgets.dp(getContext(), 48), trackHeight, Gravity.TOP | Gravity.END);
        wheelParams.rightMargin = SessionWidgets.dp(getContext(), 1);
        wheelParams.topMargin = center - trackHeight / 2;
        wheel.setLayoutParams(wheelParams);
        positionSideControls();
        wheel.reset();
    }

    private FrameLayout.LayoutParams position(int width, int height, int gravity, int offset, int top, int bottom) {
        FrameLayout.LayoutParams lp = new FrameLayout.LayoutParams(width, height, gravity);
        lp.leftMargin = offset;
        lp.topMargin = top;
        lp.bottomMargin = bottom;
        return lp;
    }

    private static final class Disc extends View {
        private final int button;
        private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);

        private final ButtonActions actions;
        private final int slop;
        private boolean held, dragging;
        private float lastX, lastY;

        Disc(Context context, int button, ButtonActions actions) {
            super(context);
            this.button = button;
            setContentDescription(context.getString(button == 0 ? R.string.session_mouse_left
                    : button == 1 ? R.string.session_mouse_right : R.string.session_mouse_middle));
            this.actions = actions;
            slop = android.view.ViewConfiguration.get(context).getScaledTouchSlop();
            setOnClickListener(v -> actions.clickMouseButton(button));
        }

        @Override public boolean onTouchEvent(MotionEvent event) {
            switch (event.getActionMasked()) {
                case MotionEvent.ACTION_DOWN:
                    lastX = event.getX();
                    lastY = event.getY();
                    held = true;
                    dragging = false;
                    setPressed(true);
                    invalidate();
                    actions.setMouseButtonDown(button, true);
                    break;
                case MotionEvent.ACTION_MOVE:
                    float dx = event.getX() - lastX, dy = event.getY() - lastY;
                    if (held && (dragging || Math.hypot(dx, dy) > slop)) {
                        dragging = true;
                        lastX = event.getX();
                        lastY = event.getY();
                        actions.moveHeldButton(dx, dy);
                    }
                    break;
                case MotionEvent.ACTION_POINTER_DOWN:
                case MotionEvent.ACTION_UP:
                case MotionEvent.ACTION_CANCEL:
                    release();
                    break;
            }
            return true;
        }

        private void release() {
            if (!held) return;
            held = false;
            setPressed(false);
            invalidate();
            actions.setMouseButtonDown(button, false);
        }

        @Override public void onWindowFocusChanged(boolean focused) {
            super.onWindowFocusChanged(focused);
            if (!focused) release();
        }

        @Override public void onVisibilityAggregated(boolean visible) {
            super.onVisibilityAggregated(visible);
            if (!visible) release();
        }

        @Override protected void onDetachedFromWindow() {
            release();
            super.onDetachedFromWindow();
        }

        @Override protected void onDraw(Canvas canvas) {
            float cx = getWidth() / 2f, cy = getHeight() / 2f;
            float radius = Math.min(Math.min(cx, cy), SessionWidgets.dp(getContext(), button == 2 ? 23 : 26));
            paint.setColor(isPressed() ? 0xC7000000 : SessionPalette.POINTER_DISC);
            canvas.drawCircle(cx, cy, radius, paint);
            if (isPressed()) {
                paint.setColor(SessionPalette.ACCENT);
                paint.setStyle(Paint.Style.STROKE);
                paint.setStrokeWidth(SessionWidgets.dp(getContext(), 1.5f));
                canvas.drawCircle(cx, cy, radius - paint.getStrokeWidth() / 2, paint);
                paint.setStyle(Paint.Style.FILL);
            }
            float w = SessionWidgets.dp(getContext(), 22), h = SessionWidgets.dp(getContext(), 30);
            RectF body = new RectF(cx - w / 2, cy - h / 2, cx + w / 2, cy + h / 2);
            paint.setColor(SessionPalette.POINTER_GLYPH);
            canvas.drawRoundRect(body, w / 2, w / 2, paint);
            paint.setColor(SessionPalette.ACCENT);
            if (button == 2) {
                canvas.drawRoundRect(cx - w * .07f, body.top + h * .08f, cx + w * .07f, body.top + h * .35f, w, w, paint);
            } else {
                canvas.save();
                canvas.clipRect(button == 0 ? body.left : cx, body.top, button == 0 ? cx : body.right, body.top + h * .31f);
                canvas.drawRoundRect(body, w / 2, w / 2, paint);
                canvas.restore();
            }
        }
    }

    private static final class Wheel extends View {
        private final IntConsumer scroll;
        private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private float displacement, origin;
        private boolean dragging;
        private final Runnable repeat = new Runnable() {
            @Override public void run() {
                if (dragging) {
                    if (Math.abs(displacement) > SessionWidgets.dp(getContext(), 3)) {
                        int lines = Math.max(1, Math.round(Math.abs(displacement) / SessionWidgets.dp(getContext(), 8)));
                        scroll.accept(displacement < 0 ? lines : -lines);
                    }
                    postDelayed(this, 90);
                }
            }
        };

        Wheel(Context context, IntConsumer scroll) {
            super(context);
            this.scroll = scroll;
            setContentDescription(context.getString(R.string.session_mouse_wheel));
            setOnClickListener(v -> scroll.accept(3));
        }

        @Override public void onVisibilityAggregated(boolean visible) {
            super.onVisibilityAggregated(visible);
            if (!visible) reset();
        }

        @Override public void onWindowFocusChanged(boolean focused) {
            super.onWindowFocusChanged(focused);
            if (!focused) reset();
        }

        private void reset() {
            dragging = false;
            removeCallbacks(repeat);
            displacement = 0;
            invalidate();
        }

        @Override protected void onDraw(Canvas canvas) {
            float w = getWidth(), h = getHeight();
            float left = (w - SessionWidgets.dp(getContext(), 30)) / 2;
            float right = w - left;
            paint.setColor(SessionPalette.POINTER_DISC);
            canvas.drawRoundRect(left, 0, right, h, (right - left) / 2, (right - left) / 2, paint);
            float thumbH = SessionWidgets.dp(getContext(), 40);
            float center = h / 2 + displacement;
            paint.setColor(SessionPalette.WHEEL_THUMB);
            canvas.drawRoundRect(left + 1, center - thumbH / 2, right - 1, center + thumbH / 2,
                    SessionWidgets.dp(getContext(), 8), SessionWidgets.dp(getContext(), 8), paint);
            paint.setColor(SessionPalette.ACCENT);
            paint.setStyle(Paint.Style.FILL);
            SessionWidgets.triangle(getContext(), canvas, paint, w / 2, center - SessionWidgets.dp(getContext(), 10), true);
            canvas.drawCircle(w / 2, center, SessionWidgets.dp(getContext(), 2.5f), paint);
            SessionWidgets.triangle(getContext(), canvas, paint, w / 2, center + SessionWidgets.dp(getContext(), 10), false);
        }

        @Override public boolean onTouchEvent(MotionEvent event) {
            switch (event.getActionMasked()) {
                case MotionEvent.ACTION_DOWN:
                    if (event.getY() < getHeight() / 3f) { scroll.accept(3); return true; }
                    if (event.getY() > getHeight() * 2f / 3f) { scroll.accept(-3); return true; }
                    dragging = true;
                    origin = event.getY();
                    repeat.run();
                    return true;
                case MotionEvent.ACTION_MOVE:
                    if (dragging) {
                        float max = (getHeight() - SessionWidgets.dp(getContext(), 40)) / 2f;
                        displacement = Math.max(-max, Math.min(max, event.getY() - origin));
                        invalidate();
                    }
                    return true;
                case MotionEvent.ACTION_POINTER_DOWN:
                case MotionEvent.ACTION_UP:
                case MotionEvent.ACTION_CANCEL:
                    reset();
                    return true;
                default:
                    return true;
            }
        }
    }
}
