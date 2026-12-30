package local.quietdesk.mobile.host;

import android.app.Activity;
import android.app.AlertDialog;
import android.graphics.Color;
import android.os.Build;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.View;
import android.widget.Button;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.R;

/** Shared styling and single-window navigation for the Share tab. */
final class HostSharingViews {
    final Activity activity;
    final MobileUi ui;

    HostSharingViews(Activity activity, MobileUi ui) {
        this.activity = activity;
        this.ui = ui;
    }

    /** A secondary page replaces the content instead of stacking another dialog. */
    final class Details {
        final AlertDialog dialog;
        private final String title;
        private final LinearLayout root;
        private final ScrollView scroll;
        private int rootOffset;

        Details(int titleRes, LinearLayout root) {
            title = activity.getString(titleRes);
            this.root = root;
            scroll = new ScrollView(activity);
            scroll.addView(root);
            dialog = ui.alert().setTitle(title).setView(scroll)
                    .setNeutralButton(R.string.roster_back, null)
                    .setPositiveButton(R.string.done, null).create();
            dialog.setOnKeyListener((d, key, event) -> {
                if (key != KeyEvent.KEYCODE_BACK || scroll.getChildAt(0) == root) return false;
                if (event.getAction() == KeyEvent.ACTION_UP && !event.isCanceled()) back();
                return true;
            });
            dialog.show();
            Button previous = dialog.getButton(AlertDialog.BUTTON_NEUTRAL);
            previous.setOnClickListener(v -> back());
            previous.setVisibility(View.GONE);
        }

        void page(int titleRes, LinearLayout content) {
            if (scroll.getChildAt(0) == root) rootOffset = scroll.getScrollY();
            replace(activity.getString(titleRes), content, 0);
        }

        void back() {
            if (scroll.getChildAt(0) != root) replace(title, root, rootOffset);
        }

        private void replace(String heading, LinearLayout content, int offset) {
            dialog.setTitle(heading);
            scroll.removeAllViews();
            scroll.addView(content);
            scroll.post(() -> {
                if (scroll.getChildAt(0) == content) scroll.scrollTo(0, offset);
            });
            dialog.getButton(AlertDialog.BUTTON_NEUTRAL).setVisibility(content == root ? View.GONE : View.VISIBLE);
            content.sendAccessibilityEvent(android.view.accessibility.AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED);
        }
    }

    Details details(int title, LinearLayout root) {
        return new Details(title, root);
    }

    LinearLayout dialogContent() {
        LinearLayout content = ui.vertical();
        content.setPadding(ui.dp(20), ui.dp(6), ui.dp(20), ui.dp(9));
        return content;
    }

    LinearLayout card(int radius, int padding) {
        LinearLayout card = ui.vertical();
        card.setBackground(ui.background(ui.surface, radius, ui.line));
        card.setClipToOutline(true);
        card.setPadding(ui.dp(padding), ui.dp(padding), ui.dp(padding), ui.dp(padding));
        return card;
    }

    LinearLayout actionRow() {
        LinearLayout row = new LinearLayout(activity);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setPadding(ui.dp(12), ui.dp(9), ui.dp(12), ui.dp(9));
        row.setMinimumHeight(ui.dp(58));
        row.setBackground(ui.ripple(Color.TRANSPARENT, 0, 0));
        row.setFocusable(true);
        if (Build.VERSION.SDK_INT >= 28) row.setScreenReaderFocusable(true);
        return row;
    }

    void addChevron(LinearLayout row) {
        ImageView chevron = new ImageView(activity);
        chevron.setImageResource(R.drawable.qd_share_chevron);
        chevron.setColorFilter(ui.muted);
        chevron.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        row.addView(chevron, new LinearLayout.LayoutParams(ui.dp(17), ui.dp(17)));
    }

    void addSectionTitle(LinearLayout parent, String title) {
        TextView heading = ui.text(title, 16, ui.text, true);
        if (Build.VERSION.SDK_INT >= 28) heading.setAccessibilityHeading(true);
        parent.addView(heading, spaced(17));
    }

    LinearLayout.LayoutParams spaced(int top) {
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(-1, -2);
        params.topMargin = ui.dp(top);
        return params;
    }

    Button button(String label, boolean primary) {
        Button button = ui.button(label, primary);
        button.setMinWidth(0);
        button.setMinimumWidth(0);
        return button;
    }

    void styleButton(Button button, int foreground, int background, int stroke) {
        button.setTextColor(foreground);
        button.setBackground(ui.ripple(background, 14, stroke));
    }
}
