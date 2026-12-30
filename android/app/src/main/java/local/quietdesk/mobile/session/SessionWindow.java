package local.quietdesk.mobile.session;

import android.animation.Animator;
import android.animation.AnimatorListenerAdapter;
import android.animation.ValueAnimator;
import android.content.Context;
import android.graphics.Rect;
import android.view.GestureDetector;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.ScaleGestureDetector;
import android.view.View;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import local.quietdesk.mobile.R;

/** Resizes the original SurfaceView's parent. Never starts a second decoder or audio client. */
final class SessionWindow extends FrameLayout {
    private final View desktop;
    private final ScrollView overview;
    private final FrameLayout gestures;
    private final TextView host, details;
    private final LinearLayout page;
    private final Runnable changed;
    private final float density;
    private float width, aspect = 1.6f;
    private float anchorX = 1, anchorY = .86f;
    private boolean small;
    private ValueAnimator animator;

    SessionWindow(Context context, View desktop, Runnable restore, Runnable disconnect, Runnable changed) {
        super(context);
        this.desktop = desktop;
        this.changed = changed;
        density = getResources().getDisplayMetrics().density;
        width = dp(278);
        setBackgroundColor(SessionPalette.BG);
        overview = new ScrollView(context);
        page = SessionWidgets.column(context);
        page.setPadding(dp(20), dp(28), dp(20), dp(224));
        page.addView(SessionWidgets.text(context, context.getString(R.string.session_current_device), 16, SessionPalette.SECONDARY, true));
        host = SessionWidgets.text(context, "", 23, SessionPalette.LABEL, true);
        host.setPadding(0, dp(12), 0, dp(18));
        host.setAccessibilityHeading(true);
        page.addView(host);
        details = SessionWidgets.text(context, "", 15, SessionPalette.LABEL, false);
        details.setPadding(dp(16), dp(16), dp(16), dp(16));
        details.setLineSpacing(dp(6), 1.0f);
        details.setBackground(SessionWidgets.shape(context, SessionPalette.CARD, 15));
        page.addView(details);
        TextView help = SessionWidgets.text(context, context.getString(R.string.session_compact_help), 14, SessionPalette.SECONDARY, false);
        help.setPadding(0, dp(14), 0, dp(14));
        page.addView(help);
        LinearLayout actions = new LinearLayout(context);
        actions.addView(button(context.getString(R.string.session_compact_restore), restore));
        actions.addView(button(context.getString(R.string.session_compact_exit), disconnect));
        page.addView(actions);
        overview.addView(page);
        overview.setVisibility(GONE);
        addView(overview, new LayoutParams(-1, -1));
        addView(desktop, new LayoutParams(-1, -1));
        gestures = new FrameLayout(context);
        gestures.setVisibility(GONE);
        gestures.setContentDescription(context.getString(R.string.session_compact_description));
        gestures.setClickable(true);
        ScaleGestureDetector scale = new ScaleGestureDetector(context, new ScaleGestureDetector.SimpleOnScaleGestureListener() {
            @Override public boolean onScale(ScaleGestureDetector detector) {
                place(bounds(getWidth(), getHeight(), density, width * detector.getScaleFactor(), aspect, anchorX, anchorY, 0, 0), true);
                return true;
            }
        });
        scale.setQuickScaleEnabled(false);
        GestureDetector drag = new GestureDetector(context, new GestureDetector.SimpleOnGestureListener() {
            @Override public boolean onDown(MotionEvent event) { return true; }
            @Override public boolean onDoubleTap(MotionEvent event) { restore.run(); return true; }
        });
        gestures.setOnTouchListener(new View.OnTouchListener() {
            float previousX, previousY;
            boolean moving;
            @Override public boolean onTouch(View v, MotionEvent event) {
                scale.onTouchEvent(event);
                drag.onTouchEvent(event);
                int action = event.getActionMasked();
                if (action == MotionEvent.ACTION_DOWN) {
                    moving = true;
                } else if (action == MotionEvent.ACTION_MOVE && event.getPointerCount() == 1 && moving && !scale.isInProgress()) {
                    place(bounds(getWidth(), getHeight(), density, width, aspect, anchorX, anchorY,
                            event.getRawX() - previousX, event.getRawY() - previousY), true);
                } else if (action != MotionEvent.ACTION_MOVE) {
                    moving = false;
                }
                previousX = event.getRawX();
                previousY = event.getRawY();
                return true;
            }
        });
        addControl(R.drawable.qd_session_fullscreen, context.getString(R.string.session_compact_restore), Gravity.START, restore);
        addControl(R.drawable.qd_session_exit, context.getString(R.string.session_compact_exit), Gravity.END, disconnect);
        addView(gestures);
    }

    void enablePicture(Runnable action) {
        View enter = button(getContext().getString(R.string.session_compact_picture), action);
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(-1, -2);
        params.topMargin = dp(12);
        page.addView(enter, params);
    }

    private int dp(int value) { return Math.round(value * density); }

    private View button(String label, Runnable action) {
        Button button = new Button(getContext());
        button.setText(label);
        button.setAllCaps(false);
        button.setTextColor(SessionPalette.LABEL);
        button.setMinimumHeight(dp(48));
        button.setOnClickListener(v -> action.run());
        button.setBackground(SessionWidgets.shape(getContext(), SessionPalette.CARD, 12));
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, -2, 1);
        lp.setMarginEnd(dp(8));
        button.setLayoutParams(lp);
        return button;
    }

    private void addControl(int icon, String label, int gravity, Runnable action) {
        View button = SessionWidgets.icon(getContext(), icon, SessionPalette.LABEL);
        button.setContentDescription(label);
        button.setPadding(dp(12), dp(12), dp(12), dp(12));
        button.setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_YES);
        button.setBackground(SessionWidgets.shape(getContext(), SessionPalette.TOAST, 22));
        button.setOnClickListener(v -> action.run());
        LayoutParams lp = new LayoutParams(dp(44), dp(44), Gravity.TOP | gravity);
        lp.setMargins(dp(4), dp(4), dp(4), 0);
        gestures.addView(button, lp);
    }

    void describe(String name, String route, int w, int h, boolean privacy) {
        host.setText(name);
        details.setText(getContext().getString(R.string.session_compact_details, w, h, route)
                + (privacy ? "\n" + getContext().getString(R.string.session_privacy) : ""));
        float ratio = w / (float) Math.max(1, h);
        if (aspect != ratio) {
            aspect = ratio;
            if (small && animator == null) place(target(), false);
        }
    }

    static Rect bounds(int w, int h, float density, float width, float aspect, float x, float y, float dx, float dy) {
        int margin = inset(w, h, density);
        int roomW = Math.max(0, w - margin * 2), roomH = Math.max(0, h - margin * 2);
        float ratio = Math.max(.85f, Math.min(2.2f, aspect));
        int max = Math.min(roomW, Math.round(Math.min(600 * density, roomH * ratio)));
        int rw = Math.min(max, Math.round(Math.max(188 * density, width)));
        int rh = Math.min(roomH, Math.round(rw / ratio));
        int left = margin + Math.max(0, Math.min(roomW - rw, Math.round((roomW - rw) * x + dx)));
        int top = margin + Math.max(0, Math.min(roomH - rh, Math.round((roomH - rh) * y + dy)));
        return new Rect(left, top, left + rw, top + rh);
    }

    private static int inset(int w, int h, float density) {
        return Math.min(Math.round(12 * density), Math.min(w, h) / 10);
    }

    private Rect target() {
        return small ? bounds(getWidth(), getHeight(), density, width, aspect, anchorX, anchorY, 0, 0)
                : new Rect(0, 0, getWidth(), getHeight());
    }

    boolean small() { return small; }
    boolean blocksInput() { return small || animator != null; }

    private void place(Rect rect, boolean remember) {
        if (remember) {
            width = rect.width();
            int margin = inset(getWidth(), getHeight(), density);
            int roomW = getWidth() - rect.width() - margin * 2;
            int roomH = getHeight() - rect.height() - margin * 2;
            if (roomW > 1) anchorX = (rect.left - margin) / (float) roomW;
            if (roomH > 1) anchorY = (rect.top - margin) / (float) roomH;
        }
        for (View layer : new View[]{desktop, gestures}) {
            LayoutParams lp = (LayoutParams) layer.getLayoutParams();
            if (lp.width != rect.width() || lp.height != rect.height()) {
                lp.width = rect.width();
                lp.height = rect.height();
                layer.setLayoutParams(lp);
            }
            layer.setTranslationX(rect.left);
            layer.setTranslationY(rect.top);
        }
    }

    void showSmall(boolean value, boolean animated) {
        if (animator != null) {
            animator.removeAllListeners();
            animator.cancel();
            animator = null;
        }
        small = value;
        desktop.setImportantForAccessibility(small ? IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS : IMPORTANT_FOR_ACCESSIBILITY_AUTO);
        if (small) overview.setVisibility(VISIBLE);
        gestures.setVisibility(GONE);
        Rect to = target();
        if (!animated || !ValueAnimator.areAnimatorsEnabled() || getWidth() == 0 || getHeight() == 0) {
            settle();
            return;
        }
        int x = Math.round(desktop.getTranslationX()), y = Math.round(desktop.getTranslationY());
        Rect from = new Rect(x, y, x + desktop.getWidth(), y + desktop.getHeight());
        animator = ValueAnimator.ofObject(new android.animation.RectEvaluator(), from, to);
        animator.setDuration(240);
        animator.addUpdateListener(step -> place((Rect) step.getAnimatedValue(), false));
        animator.addListener(new AnimatorListenerAdapter() {
            @Override public void onAnimationEnd(Animator end) { animator = null; settle(); }
        });
        changed.run();
        animator.start();
    }

    private void settle() {
        overview.setVisibility(small ? VISIBLE : GONE);
        gestures.setVisibility(small ? VISIBLE : GONE);
        if (small) {
            place(target(), false);
        } else {
            desktop.setTranslationX(0);
            desktop.setTranslationY(0);
            desktop.setLayoutParams(new LayoutParams(-1, -1));
        }
        changed.run();
    }

    @Override public boolean dispatchTouchEvent(MotionEvent event) {
        if (animator != null) return true;
        return super.dispatchTouchEvent(event);
    }

    @Override protected void onSizeChanged(int w, int h, int oldW, int oldH) {
        super.onSizeChanged(w, h, oldW, oldH);
        if (small || animator != null) post(() -> showSmall(small, false));
    }

    @Override protected void onDetachedFromWindow() {
        if (animator != null) {
            animator.removeAllListeners();
            animator.cancel();
            animator = null;
        }
        super.onDetachedFromWindow();
    }
}
