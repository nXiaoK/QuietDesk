package local.quietdesk.mobile.files;

import android.graphics.Color;
import android.text.format.Formatter;
import android.view.Gravity;
import android.view.View;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.TextView;
import java.util.EnumSet;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.files.TransferHistory.Group;
import local.quietdesk.mobile.files.TransferHistory.Item;

final class TransferPanel extends LinearLayout {
    private final MobileUi ui;
    private final TransferHistory history;
    private boolean cancelling;
    private boolean cancellable = true;
    private final EnumSet<Group> expanded = EnumSet.noneOf(Group.class);
    private final TextView activeName;
    private final TextView progress;
    private final ProgressBar meter;
    private final Button stop;

    TransferPanel(android.content.Context context, MobileUi ui, TransferHistory history, Runnable cancel) {
        super(context);
        this.ui = ui;
        this.history = history;
        setOrientation(VERTICAL);
        setBackground(ui.background(ui.surface, 16, Color.TRANSPARENT));
        setPadding(ui.dp(14), ui.dp(4), ui.dp(14), ui.dp(10));
        activeName = ui.text("", 15, ui.text, true);
        activeName.setMaxLines(2);
        progress = ui.text("", 13, ui.muted, false);
        meter = new ProgressBar(context, null, android.R.attr.progressBarStyleHorizontal);
        meter.setMax(1000);
        stop = ui.button(getContext().getString(R.string.files_cancel_transfer), false);
        stop.setTextColor(ui.danger);
        stop.setOnClickListener(v -> cancel.run());
        refresh();
    }

    void refresh() {
        removeAllViews();
        for (Group group : Group.values()) {
            int count = 0;
            for (Item row : history.items()) if (row.group() == group) count++;
            if (count == 0 && group == Group.INCOMPLETE) continue;
            boolean open = expanded.contains(group);
            boolean canOpen = count > 0 && group != Group.ACTIVE;
            String title = getContext().getString(switch (group) {
                case ACTIVE -> R.string.files_active;
                case RECEIVED -> R.string.files_received;
                case SENT -> R.string.files_sent;
                case INCOMPLETE -> R.string.files_incomplete;
            });
            String label = getContext().getString(R.string.files_group_count, title, count);
            TextView header = ui.text(label + (canOpen ? open ? "  ▾" : "  ›" : ""), 15, ui.text, true);
            header.setGravity(Gravity.CENTER_VERTICAL);
            header.setMinimumHeight(ui.dp(46));
            header.setAccessibilityHeading(true);
            if (canOpen) {
                header.setBackground(ui.ripple(Color.TRANSPARENT, 10, Color.TRANSPARENT));
                header.setContentDescription(getContext().getString(
                        open ? R.string.files_collapse_group : R.string.files_expand_group, label));
                header.setOnClickListener(v -> {
                    if (!expanded.remove(group)) expanded.add(group);
                    refresh();
                });
            }
            addView(header);
            if (group == Group.ACTIVE && count > 0) {
                addView(activeName);
                addView(progress);
                addView(meter);
                addView(stop);
                progress(cancelling, cancellable);
            } else if (open) {
                for (Item row : history.items()) if (row.group() == group) {
                    TextView item = ui.text((row.sending() ? "↑  " : "↓  ") + row.name(), 14, ui.text, true);
                    item.setMaxLines(2);
                    addView(item);
                    TextView detail = ui.text(description(row) + (row.total() < 0 ? "" : "  ·  " + size(row.bytes())), 13, ui.muted, false);
                    detail.setPadding(0, ui.dp(4), 0, ui.dp(12));
                    addView(detail);
                }
            }
        }
        addView(ui.text(getContext().getString(R.string.files_history_scope), 12, ui.muted, false));
    }

    void progress(boolean cancelling, boolean cancellable) {
        this.cancelling = cancelling;
        this.cancellable = cancellable;
        Item row = history.active();
        if (row == null) return;
        activeName.setText((row.sending() ? "↑  " : "↓  ") + row.name());
        progress.setText(description(row) + (row.total() < 0 ? "" : "  " + size(row.bytes()) + " / " + size(row.total())));
        meter.setIndeterminate(row.total() <= 0);
        if (row.total() > 0) meter.setProgress((int) (1000d * row.bytes() / row.total()));
        stop.setVisibility(cancellable ? View.VISIBLE : View.GONE);
        stop.setText(cancelling ? R.string.files_cancelling : R.string.files_cancel_transfer);
        stop.setEnabled(!cancelling && cancellable);
    }

    private String description(Item row) {
        if (row.detail() != null && !row.detail().isEmpty()) return row.detail();
        return getContext().getString(switch (row.group()) {
            case ACTIVE -> row.sending() ? R.string.files_preparing : R.string.files_receiving;
            case RECEIVED -> R.string.files_saved;
            case SENT -> R.string.files_peer_received;
            case INCOMPLETE -> R.string.files_incomplete;
        });
    }

    private String size(long bytes) { return Formatter.formatShortFileSize(getContext(), bytes); }
}
