package local.quietdesk.mobile.session;

import android.content.Context;
import android.content.res.ColorStateList;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.text.Layout;
import android.text.SpannableString;
import android.text.Spanned;
import android.text.style.RelativeSizeSpan;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.accessibility.AccessibilityNodeInfo;
import android.widget.Checkable;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.TextView;
import java.util.function.IntConsumer;

final class SessionWidgets {
    private SessionWidgets() {}

    static int dp(Context context, float value) {
        return Math.round(TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value, context.getResources().getDisplayMetrics()));
    }

    static GradientDrawable shape(Context context, int color, float radius) {
        return shape(context, color, radius, 0);
    }

    static GradientDrawable shape(Context context, int color, float radius, int stroke) {
        GradientDrawable result = new GradientDrawable();
        result.setColor(color);
        result.setCornerRadius(dp(context, radius));
        if (stroke != 0) result.setStroke(dp(context, 1), stroke);
        return result;
    }

    static void triangle(Context context, Canvas canvas, Paint paint, float cx, float cy, boolean up) {
        float halfWidth = dp(context, 5), halfHeight = dp(context, 3);
        Path path = new Path();
        path.moveTo(cx, cy + (up ? -halfHeight : halfHeight));
        path.lineTo(cx - halfWidth, cy + (up ? halfHeight : -halfHeight));
        path.lineTo(cx + halfWidth, cy + (up ? halfHeight : -halfHeight));
        path.close();
        canvas.drawPath(path, paint);
    }

    static TextView text(Context context, String value, int size, int color, boolean bold) {
        TextView result = new TextView(context);
        result.setText(value);
        result.setTextColor(color);
        result.setTextSize(TypedValue.COMPLEX_UNIT_SP, size);
        if (bold) result.setTypeface(Typeface.DEFAULT_BOLD);
        return result;
    }

    static ImageView icon(Context context, int resource, int color) {
        ImageView result = new ImageView(context);
        result.setImageResource(resource);
        result.setColorFilter(color);
        result.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        return result;
    }

    static LinearLayout column(Context context) {
        LinearLayout result = new LinearLayout(context);
        result.setOrientation(LinearLayout.VERTICAL);
        return result;
    }

    static LinearLayout card(Context context) {
        LinearLayout result = column(context);
        var colors = SessionPalette.sheet(context);
        result.setBackground(shape(context, colors.card(), 16, colors.border()));
        result.setClipToOutline(true);
        return result;
    }

    static LinearLayout row(Context context, int resource, String title, String value, boolean chevron, Runnable action) {
        return row(context, resource, title, value, chevron, action, SessionPalette.sheet(context));
    }

    static LinearLayout row(Context context, int resource, String title, String value, boolean chevron, Runnable action,
                            SessionPalette.Sheet colors) {
        LinearLayout row = new LinearLayout(context);
        row.setBaselineAligned(false);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setPadding(dp(context, 20), dp(context, 8), dp(context, 20), dp(context, 8));
        row.setMinimumHeight(dp(context, 56));
        if (resource != 0) {
            row.addView(icon(context, resource, colors.accent()),
                    new LinearLayout.LayoutParams(dp(context, 24), dp(context, 24)));
        }
        TextView label = text(context, title, 16, colors.label(), false);
        LinearLayout.LayoutParams textParams = new LinearLayout.LayoutParams(0, -2, 1);
        if (resource != 0) textParams.leftMargin = dp(context, 16);
        row.addView(value == null || value.isEmpty() ? label : valueLabels(context, label, value, colors), textParams);
        if (chevron) {
            TextView arrow = text(context, "›", 24, colors.detail(), false);
            arrow.setPadding(dp(context, 8), 0, 0, 0);
            row.addView(arrow);
        }
        if (action != null) {
            row.setOnClickListener(v -> action.run());
            row.setFocusable(true);
        }
        return row;
    }

    private static LinearLayout valueLabels(Context context, TextView title, String value, SessionPalette.Sheet colors) {
        TextView detail = text(context, value, 14, colors.detail(), false);
        boolean multiline = value.contains("\n");
        // Decoder diagnostics contain several lines. Bound remotely supplied names as well.
        detail.setMaxLines(multiline ? 24 : 6);
        detail.setEllipsize(android.text.TextUtils.TruncateAt.END);
        float inlineWidth = multiline ? Float.POSITIVE_INFINITY : Layout.getDesiredWidth(title.getText(), title.getPaint()) + dp(context, 12)
                + Layout.getDesiredWidth(value, detail.getPaint());
        LinearLayout labels = new LinearLayout(context) {
            @Override protected void onMeasure(int widthSpec, int heightSpec) {
                boolean stacked = inlineWidth > MeasureSpec.getSize(widthSpec);
                LayoutParams params = (LayoutParams) title.getLayoutParams();
                params.width = stacked ? LayoutParams.MATCH_PARENT : 0;
                params.weight = stacked ? 0 : 1;
                setOrientation(stacked ? VERTICAL : HORIZONTAL);
                super.onMeasure(widthSpec, heightSpec);
            }
        };
        labels.setGravity(Gravity.CENTER_VERTICAL);
        labels.setBaselineAligned(false);
        labels.addView(title);
        labels.addView(detail, new LinearLayout.LayoutParams(-2, -2));
        return labels;
    }

    static void addRow(LinearLayout card, View row) {
        Context context = card.getContext();
        if (card.getChildCount() != 0) {
            View divider = new View(context);
            divider.setBackgroundColor(SessionPalette.sheet(context).border());
            LinearLayout.LayoutParams line = new LinearLayout.LayoutParams(-1, 1);
            line.setMargins(dp(context, 18), 0, dp(context, 18), 0);
            card.addView(divider, line);
        }
        card.addView(row, new LinearLayout.LayoutParams(-1, -2));
    }

    static LinearLayout switchRow(Context context, String label, boolean checked, java.util.function.Consumer<Boolean> change) {
        return switchRow(context, label, null, checked, true, change);
    }

    static LinearLayout switchRow(Context context, String label, String subtitle, boolean checked, boolean enabled,
                                  java.util.function.Consumer<Boolean> change) {
        LinearLayout row = new LinearLayout(context);
        row.setGravity(Gravity.CENTER_VERTICAL);
        int vertical = subtitle == null || subtitle.isEmpty() ? 0 : dp(context, 10);
        row.setPadding(dp(context, 20), vertical, dp(context, 20), vertical);
        row.setMinimumHeight(dp(context, 56));
        LinearLayout textColumn = column(context);
        textColumn.addView(text(context, label, 16, enabled ? SessionPalette.sheet(context).label() : SessionPalette.sheet(context).detail(), false));
        if (subtitle != null && !subtitle.isEmpty()) {
            TextView subView = text(context, subtitle, 13, SessionPalette.sheet(context).detail(), false);
            LinearLayout.LayoutParams subParams = new LinearLayout.LayoutParams(-1, -2);
            subParams.topMargin = dp(context, 2);
            textColumn.addView(subView, subParams);
        }
        LinearLayout.LayoutParams textParams = new LinearLayout.LayoutParams(0, -2, 1);
        textParams.rightMargin = dp(context, 12);
        row.addView(textColumn, textParams);
        SessionSwitch toggle = new SessionSwitch(context);
        toggle.setContentDescription(label);
        toggle.setChecked(checked);
        toggle.setEnabled(enabled);
        toggle.setAlpha(enabled ? 1f : 0.45f);
        if (enabled) {
            toggle.setOnClickListener(v -> {
                toggle.toggle();
                change.accept(toggle.isChecked());
            });
            row.setOnClickListener(v -> toggle.performClick());
            row.setFocusable(true);
        } else {
            row.setEnabled(false);
            row.setClickable(false);
        }
        row.addView(toggle, new LinearLayout.LayoutParams(dp(context, 48), dp(context, 48)));
        return row;
    }

    private static final class SessionSwitch extends View implements Checkable {
        private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private boolean checked;

        SessionSwitch(Context context) {
            super(context);
        }

        @Override public void setChecked(boolean value) {
            if (checked != value) {
                checked = value;
                invalidate();
                sendAccessibilityEvent(android.view.accessibility.AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED);
            }
        }

        @Override public boolean isChecked() { return checked; }

        @Override public void toggle() { setChecked(!checked); }

        @Override public void onInitializeAccessibilityNodeInfo(AccessibilityNodeInfo info) {
            super.onInitializeAccessibilityNodeInfo(info);
            info.setClassName("android.widget.Switch");
            info.setCheckable(true);
            info.setChecked(checked);
            info.setEnabled(isEnabled());
        }

        @Override protected void onDraw(Canvas canvas) {
            float cx = getWidth() / 2f, cy = getHeight() / 2f;
            float halfWidth = dp(getContext(), 20), halfHeight = dp(getContext(), 12);
            paint.setColor(checked ? SessionPalette.ACCENT : SessionPalette.SWITCH_OFF);
            canvas.drawRoundRect(cx - halfWidth, cy - halfHeight, cx + halfWidth, cy + halfHeight,
                    halfHeight, halfHeight, paint);
            paint.setColor(SessionPalette.LABEL);
            canvas.drawCircle(cx + dp(getContext(), checked ? 8 : -8), cy, dp(getContext(), 9), paint);
        }
    }

    static LinearLayout segments(Context context, String[] labels, int selected, IntConsumer choose) {
        LinearLayout track = new LinearLayout(context);
        track.setPadding(dp(context, 3), dp(context, 3), dp(context, 3), dp(context, 3));
        track.setBackground(shape(context, SessionPalette.sheet(context).track(), 8));
        for (int i = 0; i < labels.length; i++) {
            final int index = i;
            LinearLayout segment = column(context);
            segment.setGravity(Gravity.CENTER);
            segment.setSelected(i == selected);
            segment.setContentDescription(labels[i]);
            segment.setBackground(shape(context, i == selected ? SessionPalette.SELECTED_FILL : SessionPalette.sheet(context).track(), 8));
            TextView text = text(context, labels[i], 17, i == selected ? SessionPalette.LABEL : SessionPalette.sheet(context).detail(), false);
            int newline = labels[i].indexOf('\n');
            if (newline >= 0) {
                SpannableString styled = new SpannableString(labels[i]);
                styled.setSpan(new RelativeSizeSpan(13f / 17f), newline + 1, styled.length(), Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);
                text.setText(styled);
            }
            text.setGravity(Gravity.CENTER);
            segment.addView(text);
            if (i == selected) {
                View dash = new View(context);
                dash.setBackground(shape(context, SessionPalette.LABEL, 2));
                LinearLayout.LayoutParams dashParams = new LinearLayout.LayoutParams(dp(context, 12), dp(context, 3));
                dashParams.topMargin = dp(context, 3);
                segment.addView(dash, dashParams);
            }
            segment.setOnClickListener(v -> choose.accept(index));
            track.addView(segment, new LinearLayout.LayoutParams(0, -1, 1));
        }
        return track;
    }

    static LinearLayout tile(Context context, String label, int resource, boolean selected, Runnable action) {
        LinearLayout tile = column(context);
        tile.setGravity(Gravity.CENTER);
        tile.setMinimumHeight(dp(context, 72));
        tile.setPadding(dp(context, 4), dp(context, 6), dp(context, 4), dp(context, 6));
        tile.setSelected(selected);
        tile.setFocusable(true);
        tile.setContentDescription(label);
        tile.setBackground(new RippleDrawable(ColorStateList.valueOf(0x40FFFFFF),
                shape(context, selected ? SessionPalette.SELECTED_FILL : SessionPalette.sheet(context).tile(), 12), null));
        tile.addView(icon(context, resource, selected ? SessionPalette.LABEL : SessionPalette.sheet(context).accent()),
                new LinearLayout.LayoutParams(dp(context, 22), dp(context, 22)));
        TextView text = text(context, label, 12, selected ? SessionPalette.LABEL : SessionPalette.sheet(context).label(), false);
        text.setGravity(Gravity.CENTER);
        text.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(-1, -2);
        lp.topMargin = dp(context, 4);
        tile.addView(text, lp);
        tile.setOnClickListener(v -> action.run());
        return tile;
    }
}
