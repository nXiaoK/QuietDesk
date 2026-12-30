package local.quietdesk.mobile.session;

import local.quietdesk.mobile.R;
import android.content.Context;
import android.view.Gravity;
import android.view.View;
import android.view.accessibility.AccessibilityManager;
import android.widget.LinearLayout;
import android.widget.TextView;
import java.util.ArrayList;

/** A single live region shared by connection, privacy, and action feedback. */
final class SessionNotices extends LinearLayout {
    enum Kind { CELLULAR, PRIVACY, MESSAGE }
    record Notice(Kind kind, String text, int color, long duration) {}

    static final class Queue {
        private final ArrayList<Notice> pending = new ArrayList<>();
        void offer(Notice row) {
            int index = 0;
            for (Notice existing : pending) {
                if (existing.kind == row.kind && existing.text.equals(row.text)) return;
                if (existing.kind.ordinal() >= row.kind.ordinal()) index++;
            }
            pending.add(index, row);
            if (pending.size() > 8) pending.remove(8);
        }
        void remove(Kind kind) { pending.removeIf(row -> row.kind == kind); }
        void finish(Notice row) { if (first() == row && row != null) pending.remove(0); }
        Notice first() { return pending.isEmpty() ? null : pending.get(0); }
    }

    private static final String SILENT = "hide_privacy_notice";
    private final Queue queue = new Queue();
    private final TextView message;
    private final TextView silence;
    private final TextView close;
    private Notice shown;
    private Runnable timeout;
    private boolean privacy, cellular, ready, inPanel;

    SessionNotices(Context context) {
        super(context);
        setGravity(Gravity.CENTER);
        int inset = Math.round(8 * getResources().getDisplayMetrics().density);
        setPadding(inset, inset / 2, inset / 2, inset / 2);
        setBackground(SessionWidgets.shape(context, SessionPalette.TOAST, 12));
        setVisibility(GONE);
        message = SessionWidgets.text(context, "", 14, SessionPalette.LABEL, false);
        message.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        message.setPadding(inset / 2, inset, inset, inset);
        message.setMaxLines(4);
        addView(message, new LayoutParams(-2, -2, 1));
        silence = action(getContext().getString(R.string.session_privacy_silence), inset);
        silence.setOnClickListener(v -> {
            preferences().edit().putBoolean(SILENT, true).apply();
            dismiss(shown);
        });
        close = action("×", inset);
        close.setTextSize(22);
        close.setContentDescription(getContext().getString(R.string.session_privacy_dismiss));
        close.setOnClickListener(v -> dismiss(shown));
        setOnClickListener(v -> dismiss(shown));
    }

    private android.content.SharedPreferences preferences() {
        return getContext().getSharedPreferences("quietdesk_session_notices", Context.MODE_PRIVATE);
    }

    private TextView action(String label, int inset) {
        TextView button = SessionWidgets.text(getContext(), label, 13, SessionPalette.LABEL, true);
        button.setGravity(Gravity.CENTER);
        button.setFocusable(true);
        button.setMinimumWidth(6 * inset);
        button.setMinimumHeight(6 * inset);
        button.setPadding(inset, 0, inset, 0);
        addView(button);
        return button;
    }

    void message(String text, int color, long duration) {
        queue.offer(new Notice(Kind.MESSAGE, text, color, duration));
        render();
    }

    void state(boolean ready, boolean inPanel, boolean privacy, boolean cellular) {
        this.ready = ready;
        this.inPanel = inPanel;
        if (this.privacy != privacy) {
            this.privacy = privacy;
            queue.remove(Kind.PRIVACY);
            if (privacy && !preferences().getBoolean(SILENT, false))
                queue.offer(new Notice(Kind.PRIVACY, getContext().getString(R.string.session_privacy), SessionPalette.LABEL, 7000));
        }
        if (this.cellular != cellular) {
            this.cellular = cellular;
            queue.remove(Kind.CELLULAR);
            if (cellular) queue.offer(new Notice(Kind.CELLULAR, getContext().getString(R.string.session_cellular), SessionPalette.LABEL, 3500));
        }
        render();
    }

    private void dismiss(Notice row) {
        if (row == null || row != shown) return;
        queue.finish(row);
        render();
    }

    private void render() {
        Notice next = ready ? queue.first() : null;
        if (next != null && inPanel && next.kind != Kind.MESSAGE) next = null;
        if (shown == next) return;
        if (timeout != null) removeCallbacks(timeout);
        animate().cancel();
        shown = next;
        if (next == null) {
            setVisibility(GONE);
            return;
        }
        boolean hasButtons = next.kind == Kind.PRIVACY;
        silence.setVisibility(hasButtons ? VISIBLE : GONE);
        close.setVisibility(hasButtons ? VISIBLE : GONE);
        message.setText(next.text);
        message.setTextColor(next.color);
        setVisibility(VISIBLE);
        setAlpha(0f);
        animate().alpha(1f).setDuration(140).start();
        Notice current = next;
        timeout = () -> {
            if (shown == current) animate().alpha(0f).setDuration(160).withEndAction(() -> dismiss(current)).start();
        };
        int flags = AccessibilityManager.FLAG_CONTENT_TEXT;
        if (hasButtons) flags |= AccessibilityManager.FLAG_CONTENT_CONTROLS;
        AccessibilityManager service = getContext().getSystemService(AccessibilityManager.class);
        int delay = (int) current.duration;
        postDelayed(timeout, service == null ? delay : service.getRecommendedTimeoutMillis(delay, flags));
    }

    @Override protected void onDetachedFromWindow() {
        if (timeout != null) removeCallbacks(timeout);
        animate().cancel();
        shown = null;
        super.onDetachedFromWindow();
    }
}
