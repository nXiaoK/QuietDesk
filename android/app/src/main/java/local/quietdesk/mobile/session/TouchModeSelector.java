package local.quietdesk.mobile.session;

import android.animation.ValueAnimator;
import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.view.Gravity;
import android.widget.LinearLayout;
import android.widget.TextView;
import java.util.function.IntConsumer;
import local.quietdesk.mobile.R;

/** Moves a single highlight under the labels. Selection and the associated switch change immediately. */
final class TouchModeSelector extends LinearLayout {
    private final ValueAnimator animation = new ValueAnimator();
    private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final int radius, dashHalf, dashHeight, dashGap;
    private int selected;
    private float position;

    TouchModeSelector(Context context, boolean direct, IntConsumer choose) {
        super(context);
        int inset = SessionWidgets.dp(context, 3);
        radius = SessionWidgets.dp(context, 8);
        dashHalf = SessionWidgets.dp(context, 6);
        dashHeight = inset;
        dashGap = SessionWidgets.dp(context, 5);
        setPadding(inset, inset, inset, inset);
        setBackground(SessionWidgets.shape(context, SessionPalette.sheet(context).track(), 8));
        setWillNotDraw(false);
        setMinimumHeight(SessionWidgets.dp(context, 54));
        animation.setDuration(240);
        animation.addUpdateListener(value -> {
            position = (float) value.getAnimatedValue();
            invalidate();
        });
        for (int i = 0; i < 2; i++) {
            int index = i;
            String label = context.getString(i == 0 ? R.string.panel_direct_touch : R.string.panel_pointer);
            TextView item = SessionWidgets.text(context, label, 17, SessionPalette.LABEL, false);
            item.setGravity(Gravity.CENTER);
            item.setPadding(inset, inset, inset, inset + dashHeight + dashGap);
            item.setOnClickListener(v -> {
                if (index == selected) return;
                updateLabels(index);
                choose.accept(index);
                animation.cancel();
                animation.setFloatValues(position, index);
                animation.start();
            });
            addView(item, new LayoutParams(0, -1, 1));
        }
        updateLabels(direct ? 0 : 1);
        position = selected;
    }

    private void updateLabels(int index) {
        selected = index;
        for (int i = 0; i < getChildCount(); i++) {
            TextView item = (TextView) getChildAt(i);
            item.setSelected(i == index);
            item.setTextColor(i == index ? SessionPalette.LABEL : SessionPalette.sheet(getContext()).detail());
        }
    }

    @Override protected void onDraw(Canvas canvas) {
        super.onDraw(canvas);
        float left = getChildAt(0).getLeft() * (1 - position) + getChildAt(1).getLeft() * position;
        float right = getChildAt(0).getRight() * (1 - position) + getChildAt(1).getRight() * position;
        float center = (left + right) / 2;
        float bottom = getHeight() - getPaddingBottom();
        paint.setColor(SessionPalette.SELECTED_FILL);
        canvas.drawRoundRect(left, getPaddingTop(), right, bottom, radius, radius, paint);
        paint.setColor(SessionPalette.LABEL);
        canvas.drawRoundRect(center - dashHalf, bottom - dashGap - dashHeight, center + dashHalf,
                bottom - dashGap, dashHeight, dashHeight, paint);
    }

    @Override protected void onDetachedFromWindow() {
        animation.cancel();
        position = selected;
        super.onDetachedFromWindow();
    }
}
