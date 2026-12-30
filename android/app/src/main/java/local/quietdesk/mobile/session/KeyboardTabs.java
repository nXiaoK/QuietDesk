package local.quietdesk.mobile.session;

import android.animation.ValueAnimator;
import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.widget.LinearLayout;
import android.widget.TextView;

final class KeyboardTabs extends LinearLayout {
    private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final ValueAnimator animation = new ValueAnimator();
    private final int thickness;
    private float position;
    private int target;

    KeyboardTabs(Context context) {
        super(context);
        thickness = SessionWidgets.dp(context, 2);
        paint.setColor(SessionPalette.KEYBOARD_ACCENT);
        animation.setDuration(220);
        animation.addUpdateListener(value -> {
            position = (float) value.getAnimatedValue();
            invalidate();
        });
    }

    void select(int index) {
        if (target == index) return;
        animation.cancel();
        target = index;
        if (isShown() && isLaidOut()) {
            animation.setFloatValues(position, index);
            animation.start();
        } else {
            position = index;
            invalidate();
        }
    }

    @Override protected void dispatchDraw(Canvas canvas) {
        super.dispatchDraw(canvas);
        float x = 0, width = 0;
        for (int i = 0; i < 2; i++) {
            TextView tab = (TextView) getChildAt(i);
            float weight = i == 0 ? 1 - position : position;
            x += (tab.getLeft() + tab.getRight()) * 0.5f * weight;
            width += tab.getPaint().measureText(tab.getText().toString()) * weight;
        }
        canvas.drawRoundRect(x - width / 2, getHeight() - thickness, x + width / 2, getHeight(),
                thickness, thickness, paint);
    }

    @Override protected void onDetachedFromWindow() {
        animation.cancel();
        position = target;
        super.onDetachedFromWindow();
    }
}
