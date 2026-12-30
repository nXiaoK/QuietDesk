package local.quietdesk.mobile.session;

import android.animation.Animator;
import android.animation.AnimatorListenerAdapter;
import android.animation.ValueAnimator;
import android.content.Context;
import android.graphics.drawable.GradientDrawable;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.animation.AccelerateInterpolator;
import android.view.animation.DecelerateInterpolator;
import android.widget.FrameLayout;
import android.widget.LinearLayout;

/** Bottom sheet measured against the usable desktop after the dock and system insets. */
final class OperationsSheet extends LinearLayout {
    private boolean landscape, interactive;
    private ValueAnimator motion;

    OperationsSheet(Context context) {
        super(context);
        setOrientation(VERTICAL);
        setClickable(true);
        setClipToOutline(true);
        hide();
    }

    void position(boolean landscape) {
        this.landscape = landscape;
        float r = SessionWidgets.dp(getContext(), 16);
        GradientDrawable background = new GradientDrawable();
        background.setColor(SessionPalette.sheet(getContext()).panel());
        background.setCornerRadii(new float[] {r, r, r, r, 0, 0, 0, 0});
        setBackground(background);
        setLayoutParams(new FrameLayout.LayoutParams(-1, -1, Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL));
        place(getAlpha());
    }

    @Override protected void onMeasure(int widthSpec, int heightSpec) {
        int width = MeasureSpec.getSize(widthSpec), height = MeasureSpec.getSize(heightSpec);
        int minimum = SessionWidgets.dp(getContext(), 320);
        int maximum = SessionWidgets.dp(getContext(), 720);
        width = Math.min(width, SessionWidgets.dp(getContext(), 560));
        int preferred = Math.round(height * (landscape ? .9f : .78f));
        height = Math.min(height, Math.max(minimum, Math.min(maximum, preferred)));
        super.onMeasure(MeasureSpec.makeMeasureSpec(width, MeasureSpec.EXACTLY),
                MeasureSpec.makeMeasureSpec(height, MeasureSpec.EXACTLY));
    }

    @Override protected void onSizeChanged(int w, int h, int oldW, int oldH) {
        super.onSizeChanged(w, h, oldW, oldH);
        place(getAlpha());
    }

    private void place(float progress) {
        setAlpha(progress);
        setTranslationY((1 - progress) * getHeight());
    }

    boolean interactive() { return interactive; }

    private void setInteractive(boolean enabled) {
        interactive = enabled;
        setDescendantFocusability(enabled ? FOCUS_AFTER_DESCENDANTS : FOCUS_BLOCK_DESCENDANTS);
        setImportantForAccessibility(enabled ? IMPORTANT_FOR_ACCESSIBILITY_AUTO : IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS);
        if (!enabled) {
            clearFocus();
            cancelPendingInputEvents();
        }
    }

    @Override public boolean onInterceptTouchEvent(MotionEvent event) {
        return !interactive || super.onInterceptTouchEvent(event);
    }

    @Override public boolean dispatchGenericMotionEvent(MotionEvent event) {
        return !interactive || super.dispatchGenericMotionEvent(event);
    }

    void show() {
        setVisibility(VISIBLE);
        slide(true, () -> setInteractive(true));
    }

    void dismiss(Runnable closed) { slide(false, closed); }

    void hide() {
        stopMotion();
        setInteractive(false);
        setVisibility(GONE);
        place(0);
    }

    private void slide(boolean opening, Runnable finished) {
        stopMotion();
        setInteractive(false);
        float target = opening ? 1 : 0;
        if (!ValueAnimator.areAnimatorsEnabled() || getAlpha() == target) {
            place(target);
            finished.run();
            return;
        }
        motion = ValueAnimator.ofFloat(getAlpha(), target);
        motion.setDuration(opening ? 200 : 170);
        motion.setInterpolator(opening ? new DecelerateInterpolator() : new AccelerateInterpolator());
        motion.addUpdateListener(value -> place((float) value.getAnimatedValue()));
        motion.addListener(new AnimatorListenerAdapter() {
            @Override public void onAnimationEnd(Animator animation) {
                if (motion != animation) return;
                motion = null;
                finished.run();
            }
        });
        motion.start();
    }

    private void stopMotion() {
        if (motion == null) return;
        motion.removeAllListeners();
        motion.cancel();
        motion = null;
    }

    @Override protected void onDetachedFromWindow() {
        stopMotion();
        super.onDetachedFromWindow();
    }
}
