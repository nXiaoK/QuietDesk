package local.quietdesk.mobile.session;

import android.content.Context;
import android.view.Gravity;
import android.view.View;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.ScrollView;
import android.widget.TextView;
import local.quietdesk.mobile.R;

/** Black desktop cover. Handshake and presentation share one fixed cancel target. */
final class ConnectionProgressView extends LinearLayout {
    private final TextView message;
    private final Button cancel;

    ConnectionProgressView(Context context, Runnable onCancel) {
        super(context);
        setOrientation(VERTICAL);
        setGravity(Gravity.CENTER_HORIZONTAL);
        setBackgroundColor(android.graphics.Color.BLACK);
        setClickable(true);
        int unit = Math.round(4 * getResources().getDisplayMetrics().density);
        setPadding(4 * unit, 5 * unit, 4 * unit, 5 * unit);
        ScrollView viewport = new ScrollView(context);
        viewport.setFillViewport(true);
        FrameLayout center = new FrameLayout(context);
        LinearLayout card = new LinearLayout(context);
        card.setGravity(Gravity.CENTER);
        card.setBackground(SessionWidgets.shape(context, SessionPalette.PANEL, 16));
        card.setPadding(5 * unit, 4 * unit, 5 * unit, 4 * unit);
        ProgressBar spinner = new ProgressBar(context);
        spinner.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        card.addView(spinner, new LayoutParams(5 * unit, 5 * unit));
        message = SessionWidgets.text(context, "", 15, SessionPalette.LABEL, true);
        message.setPadding(3 * unit, 0, 0, 0);
        message.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        card.addView(message);
        center.addView(card, new FrameLayout.LayoutParams(-2, -2, Gravity.CENTER));
        viewport.addView(center);
        addView(viewport, new LayoutParams(-1, 0, 1));
        cancel = new Button(context);
        cancel.setAllCaps(false);
        cancel.setText(R.string.cancel_connect);
        cancel.setTextColor(SessionPalette.LABEL);
        cancel.setMinimumHeight(12 * unit);
        cancel.setBackground(new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x339CB9FF), SessionWidgets.shape(context, SessionPalette.PANEL, 12), null));
        cancel.setOnClickListener(v -> onCancel.run());
        addView(cancel, new LayoutParams(49 * unit, -2));
        show(R.string.connect_secure);
    }

    void show(int messageId) {
        message.setText(messageId);
        setVisibility(VISIBLE);
    }
}
