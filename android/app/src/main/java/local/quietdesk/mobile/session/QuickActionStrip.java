package local.quietdesk.mobile.session;

import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.view.MotionEvent;
import android.view.ViewConfiguration;
import android.widget.HorizontalScrollView;
import android.widget.LinearLayout;
import java.util.function.IntConsumer;
import local.quietdesk.mobile.R;

/** Whole, equally sized actions inside the vertically scrolling operations sheet. */
final class QuickActionStrip extends HorizontalScrollView {
    private final LinearLayout tiles;
    private final IntConsumer remember;
    private final Paint indicator = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final int gap, slop;
    private int columns, leading;
    private float stride, downX, downY;
    private boolean touching, deciding, restore;
    private final Runnable align = () -> smoothScrollTo(offset(leading), 0);

    QuickActionStrip(Context context, int first, IntConsumer remember) {
        super(context);
        this.remember = remember;
        leading = first;
        gap = SessionWidgets.dp(context, 8);
        slop = ViewConfiguration.get(context).getScaledTouchSlop();
        setHorizontalScrollBarEnabled(false);
        setOverScrollMode(OVER_SCROLL_NEVER);
        setContentDescription(context.getString(R.string.panel_quick_actions));
        tiles = new LinearLayout(context);
        addView(tiles);
    }

    void add(String label, int icon, boolean selected, Runnable action) {
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(0, LayoutParams.MATCH_PARENT);
        if (tiles.getChildCount() > 0) params.leftMargin = gap;
        tiles.addView(SessionWidgets.tile(getContext(), label, icon, selected, action), params);
    }

    private int offset(int index) { return Math.round(index * stride); }

    private int clamp(int index) {
        return Math.max(0, Math.min(tiles.getChildCount() - columns, index));
    }

    @Override protected void onMeasure(int widthSpec, int heightSpec) {
        int width = MeasureSpec.getSize(widthSpec);
        int count = tiles.getChildCount();
        float font = getResources().getConfiguration().fontScale;
        int limit = font >= 1.9f ? 1 : font >= 1.4f ? 2 : font >= 1.15f ? 3 : 4;
        int fit = (width + gap) / (SessionWidgets.dp(getContext(), 64) + gap);
        int visible = Math.max(1, Math.min(count, Math.min(limit, fit)));
        float step = (width + gap) / (float) visible;
        if (columns != visible || stride != step) {
            columns = visible;
            stride = step;
            for (int i = 0; i < count; i++) {
                tiles.getChildAt(i).getLayoutParams().width = offset(i + 1) - offset(i) - gap;
            }
            tiles.forceLayout();
            setPadding(0, 0, 0, count > columns ? SessionWidgets.dp(getContext(), 10) : 0);
            restore = true;
        }
        super.onMeasure(widthSpec, heightSpec);
    }

    @Override protected void onLayout(boolean changed, int l, int t, int r, int b) {
        super.onLayout(changed, l, t, r, b);
        if (restore) {
            leading = clamp(leading);
            scrollTo(offset(leading), 0);
            remember.accept(leading);
            restore = false;
        }
    }

    @Override public boolean dispatchTouchEvent(MotionEvent event) {
        int action = event.getActionMasked();
        if (action == MotionEvent.ACTION_DOWN) {
            removeCallbacks(align);
            downX = event.getX();
            downY = event.getY();
            deciding = touching = true;
            // Only defer the outer ScrollView. This view must still intercept drags over a button.
            if (getParent() != null) getParent().requestDisallowInterceptTouchEvent(true);
        } else if (deciding && action == MotionEvent.ACTION_MOVE) {
            float dx = Math.abs(event.getX() - downX), dy = Math.abs(event.getY() - downY);
            if (Math.max(dx, dy) > slop) {
                deciding = false;
                if (getParent() != null) getParent().requestDisallowInterceptTouchEvent(dx >= dy);
            }
        } else if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL) {
            deciding = touching = false;
            scheduleAlignment();
        }
        return super.dispatchTouchEvent(event);
    }

    @Override protected void onScrollChanged(int x, int y, int oldX, int oldY) {
        super.onScrollChanged(x, y, oldX, oldY);
        if (restore || stride == 0) return;
        leading = clamp(Math.round(x / stride));
        remember.accept(leading);
        if (!touching) scheduleAlignment();
    }

    // Wait for native flings, accessibility scrolling and keyboard navigation to settle.
    private void scheduleAlignment() {
        removeCallbacks(align);
        if (getScrollX() != offset(leading)) postDelayed(align, 80);
    }

    @Override protected void onDetachedFromWindow() {
        removeCallbacks(align);
        super.onDetachedFromWindow();
    }

    @Override protected void dispatchDraw(Canvas canvas) {
        super.dispatchDraw(canvas);
        int count = tiles.getChildCount();
        if (count <= columns) return;
        float width = Math.min(getWidth(), SessionWidgets.dp(getContext(), 48));
        float height = SessionWidgets.dp(getContext(), 3);
        float x = getScrollX() + (getWidth() - width) / 2f, y = getHeight() - height;
        indicator.setColor(SessionPalette.PAGE_DOT_OFF);
        canvas.drawRoundRect(x, y, x + width, getHeight(), height, height, indicator);
        float unit = width / count;
        x += unit * getScrollX() / stride;
        indicator.setColor(SessionPalette.PAGE_DOT_ON);
        canvas.drawRoundRect(x, y, x + unit * columns, getHeight(), height, height, indicator);
    }
}
