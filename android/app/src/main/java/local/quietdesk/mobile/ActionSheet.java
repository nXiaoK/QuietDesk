package local.quietdesk.mobile;

import android.app.Activity;
import android.app.Dialog;
import android.graphics.Color;
import android.graphics.drawable.ColorDrawable;
import android.graphics.drawable.GradientDrawable;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.Window;
import android.view.WindowManager;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import local.quietdesk.mobile.MobileUi.Icon;

/** A single scrollable native sheet. Release the window before opening an
 * editor, a permission prompt or the next destination. */
public final class ActionSheet {
    private final Activity owner;
    private final MobileUi ui;
    private final Dialog dialog;
    private final LinearLayout body;
    private boolean leaving;

    public ActionSheet(Activity owner, String title, String subtitle) {
        this.owner = owner;
        ui = new MobileUi(owner);
        dialog = new Dialog(owner, ui.dark ? android.R.style.Theme_Material_Dialog_NoActionBar
                : android.R.style.Theme_Material_Light_Dialog_NoActionBar);
        dialog.setTitle(title);
        dialog.setCanceledOnTouchOutside(true);
        LinearLayout root = ui.vertical();
        int round = ui.dp(23);
        GradientDrawable shape = ui.background(ui.surface, 0, 0);
        shape.setCornerRadii(new float[]{round, round, round, round, 0, 0, 0, 0});
        root.setBackground(shape);
        root.setPadding(ui.dp(17), ui.dp(9), ui.dp(17), ui.dp(12));
        View handle = new View(owner);
        handle.setBackground(ui.background(ui.line, 3, 0));
        LinearLayout.LayoutParams grip = new LinearLayout.LayoutParams(ui.dp(37), ui.dp(4));
        grip.gravity = Gravity.CENTER_HORIZONTAL;
        root.addView(handle, grip);
        TextView heading = ui.text(title, 20, ui.text, true);
        heading.setAccessibilityHeading(true);
        heading.setMaxLines(2);
        heading.setEllipsize(android.text.TextUtils.TruncateAt.END);
        heading.setPadding(ui.dp(8), ui.dp(15), ui.dp(8), ui.dp(4));
        root.addView(heading);
        if (subtitle != null && !subtitle.trim().isEmpty()) {
            TextView hint = ui.text(subtitle, 13, ui.muted, false);
            hint.setMaxLines(2);
            hint.setEllipsize(android.text.TextUtils.TruncateAt.END);
            hint.setPadding(ui.dp(8), 0, ui.dp(8), ui.dp(8));
            root.addView(hint);
        }
        ScrollView scroll = new ScrollView(owner);
        scroll.setVerticalFadingEdgeEnabled(true);
        body = ui.vertical();
        scroll.addView(body);
        root.addView(scroll, new LinearLayout.LayoutParams(-1, -2, 1f));
        Button cancel = ui.button(owner.getString(android.R.string.cancel), false);
        cancel.setOnClickListener(v -> dialog.dismiss());
        LinearLayout.LayoutParams footer = new LinearLayout.LayoutParams(-1, -2);
        footer.topMargin = ui.dp(9);
        root.addView(cancel, footer);
        dialog.setContentView(root);
    }

    public void item(Icon mark, String label, boolean enabled, Runnable click) {
        item(mark, label, enabled, false, click);
    }

    public void item(Icon mark, String label, boolean enabled, boolean destructive, Runnable click) {
        Button button = ui.button(label, false);
        int tint = !enabled ? ui.muted : destructive ? ui.danger : ui.text;
        button.setTextColor(tint);
        button.setTextSize(16);
        button.setTypeface(android.graphics.Typeface.DEFAULT);
        button.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
        button.setPaddingRelative(ui.dp(10), ui.dp(9), ui.dp(8), ui.dp(9));
        button.setMinHeight(ui.dp(51));
        button.setBackground(ui.ripple(Color.TRANSPARENT, 13, 0));
        button.setCompoundDrawablesRelativeWithIntrinsicBounds(ui.icon(mark, 21, enabled && !destructive ? ui.brand : tint), null, null, null);
        button.setCompoundDrawablePadding(ui.dp(14));
        button.setEnabled(enabled);
        if (!enabled) button.setAlpha(.66f);
        button.setOnClickListener(v -> {
            if (leaving) return;
            leaving = true;
            dialog.dismiss();
            owner.getWindow().getDecorView().post(() -> {
                if (!owner.isFinishing() && !owner.isDestroyed()) click.run();
            });
        });
        body.addView(button, new LinearLayout.LayoutParams(-1, -2));
    }

    public void show() {
        if (owner.isDestroyed() || owner.isFinishing()) return;
        Window w = dialog.getWindow();
        w.setGravity(Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL);
        w.setBackgroundDrawable(new ColorDrawable(Color.TRANSPARENT));
        w.setDimAmount(.43f);
        w.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE);
        dialog.show();
        int width = owner.getWindow().getDecorView().getWidth();
        w.setLayout(width > ui.dp(600) ? ui.dp(560) : ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
    }
}
