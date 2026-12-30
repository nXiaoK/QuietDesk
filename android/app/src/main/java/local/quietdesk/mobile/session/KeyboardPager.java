package local.quietdesk.mobile.session;

import android.animation.ValueAnimator;
import android.content.Context;
import android.view.MotionEvent;
import android.view.VelocityTracker;
import android.view.View;
import android.view.ViewConfiguration;
import android.view.ViewGroup;
import android.view.animation.DecelerateInterpolator;
import android.widget.FrameLayout;
import java.util.function.IntConsumer;

/** Only the key rows move. The modifier strip and page targets live outside this view. */
final class KeyboardPager extends FrameLayout {
    private final int slop;
    private final IntConsumer selection;
    private final ValueAnimator settle = new ValueAnimator();
    private VelocityTracker velocity;
    private float startX, startY, startPosition, position;
    private boolean dragging, cancelled;
    private int selected;

    KeyboardPager(Context context, ViewGroup letters, ViewGroup functions, int initial, IntConsumer selection) {
        super(context);
        this.selection = selection;
        slop = ViewConfiguration.get(context).getScaledTouchSlop();
        addView(letters, new LayoutParams(-1, -2));
        addView(functions, new LayoutParams(-1, -2));
        settle.setDuration(210);
        settle.setInterpolator(new DecelerateInterpolator());
        settle.addUpdateListener(animation -> moveTo((float) animation.getAnimatedValue()));
        selected = initial;
        moveTo(selected);
        updateAccessibility();
    }

    private void moveTo(float value) {
        position = Math.max(0, Math.min(1, value));
        for (int i = 0; i < getChildCount(); i++) getChildAt(i).setTranslationX((i - position) * getWidth());
    }

    private void updateAccessibility() {
        for (int i = 0; i < getChildCount(); i++) {
            View page = getChildAt(i);
            page.setImportantForAccessibility(i == selected ? IMPORTANT_FOR_ACCESSIBILITY_AUTO
                    : IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS);
            ((ViewGroup) page).setDescendantFocusability(i == selected
                    ? FOCUS_AFTER_DESCENDANTS : FOCUS_BLOCK_DESCENDANTS);
        }
    }

    void select(int page) {
        settle.cancel();
        if (page != selected) {
            selected = page;
            selection.accept(page);
            updateAccessibility();
        }
        if (position == page) return;
        if (!isAttachedToWindow() || !isShown()) {
            moveTo(page);
            return;
        }
        settle.setFloatValues(position, page);
        settle.start();
    }

    @Override protected void onSizeChanged(int w, int h, int oldW, int oldH) {
        super.onSizeChanged(w, h, oldW, oldH);
        resetGesture();
    }

    @Override public boolean onInterceptTouchEvent(MotionEvent event) {
        switch (event.getActionMasked()) {
            case MotionEvent.ACTION_DOWN:
                // A tap on a moving key must never be forwarded to the host.
                boolean moving = settle.isRunning();
                settle.cancel();
                startX = event.getX();
                startY = event.getY();
                startPosition = position;
                cancelled = dragging = false;
                clearVelocity();
                velocity = VelocityTracker.obtain();
                velocity.addMovement(event);
                return moving;
            case MotionEvent.ACTION_POINTER_DOWN:
                cancelled = true;
                return true;
            case MotionEvent.ACTION_MOVE:
                return track(event);
            case MotionEvent.ACTION_UP:
            case MotionEvent.ACTION_CANCEL:
                clearVelocity();
                break;
        }
        return false;
    }

    private boolean track(MotionEvent event) {
        if (velocity != null) velocity.addMovement(event);
        float dx = event.getX() - startX;
        if (!dragging && !cancelled && Math.abs(dx) > slop && Math.abs(dx) > Math.abs(event.getY() - startY)) {
            dragging = true;
            requestDisallowInterceptTouchEvent(true);
        }
        if (dragging && !cancelled) moveTo(startPosition - dx / Math.max(1, getWidth()));
        return dragging || cancelled;
    }

    @Override public boolean onTouchEvent(MotionEvent event) {
        switch (event.getActionMasked()) {
            case MotionEvent.ACTION_POINTER_DOWN:
                cancelled = true;
                break;
            case MotionEvent.ACTION_MOVE:
                track(event);
                break;
            case MotionEvent.ACTION_UP:
            case MotionEvent.ACTION_CANCEL:
                int destination = selected;
                if (event.getActionMasked() == MotionEvent.ACTION_UP && dragging && !cancelled && velocity != null) {
                    velocity.addMovement(event);
                    velocity.computeCurrentVelocity(1000);
                    float projected = position - 0.12f * velocity.getXVelocity() / Math.max(1, getWidth());
                    destination = projected >= 0.5f ? 1 : 0;
                }
                clearVelocity();
                select(destination);
                break;
        }
        return true;
    }

    private void clearVelocity() {
        if (velocity != null) velocity.recycle();
        velocity = null;
    }

    private void resetGesture() {
        settle.cancel();
        clearVelocity();
        cancelled = true;
        dragging = false;
        moveTo(selected);
    }

    @Override protected void onVisibilityChanged(View changedView, int visibility) {
        super.onVisibilityChanged(changedView, visibility);
        if (visibility != VISIBLE && settle != null) resetGesture();
    }

    @Override protected void onDetachedFromWindow() {
        resetGesture();
        super.onDetachedFromWindow();
    }
}
