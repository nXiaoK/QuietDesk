package local.quietdesk.mobile.session;

import local.quietdesk.mobile.R;
import local.quietdesk.mobile.MobileUi;
import android.app.Activity;
import android.app.AlertDialog;
import android.text.InputType;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import org.json.JSONObject;

import java.util.ArrayDeque;
import java.util.function.BiConsumer;

public final class SessionChatPanel {
    private record Line(boolean local, String text) {}
    private final ArrayDeque<Line> transcript = new ArrayDeque<>();
    private boolean localConsent;
    private boolean peerConsent;
    private boolean canConsent;
    private AlertDialog dialog;
    private ScrollView transcriptView;
    private TextView messages;
    private TextView status;
    private Button consentButton;
    private Button sendButton;
    private EditText text;

    public void show(Activity activity, boolean canConsent, BiConsumer<Boolean, String> command) {
        close();
        this.canConsent = canConsent;
        MobileUi ui = new MobileUi(activity);
        LinearLayout panel = ui.vertical();
        int padding = ui.dp(16);
        panel.setPadding(padding, padding, padding, 0);
        status = ui.text("", 14, ui.muted, false);
        panel.addView(status);
        messages = ui.text("", 15, ui.text, false);
        messages.setTextIsSelectable(true);
        transcriptView = new ScrollView(activity);
        transcriptView.addView(messages);
        panel.addView(transcriptView, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, padding * 8));
        consentButton = ui.button("", false);
        consentButton.setOnClickListener(v -> command.accept(!localConsent, null));
        panel.addView(consentButton);
        text = ui.input(activity.getString(R.string.session_chat_hint), "", InputType.TYPE_CLASS_TEXT);
        panel.addView(text);
        sendButton = ui.button(activity.getString(R.string.session_send), true);
        sendButton.setOnClickListener(v -> {
            String message = text.getText().toString().trim();
            if (message.isEmpty()) return;
            if (message.getBytes(java.nio.charset.StandardCharsets.UTF_8).length > 1024) {
                Toast.makeText(activity, R.string.session_chat_too_long, Toast.LENGTH_SHORT).show();
                return;
            }
            command.accept(null, message);
        });
        panel.addView(sendButton);
        AlertDialog opened = ui.alert().setTitle(R.string.op_chat).setView(panel)
                .setNegativeButton(R.string.session_close, null).create();
        dialog = opened;
        opened.setOnDismissListener(d -> { if (dialog == opened) clearViews(); });
        opened.show();
        render();
    }

    public void permission(boolean allowed) {
        canConsent = allowed;
        if (!allowed) resetConversation();
        render();
    }

    public void receive(JSONObject event) {
        switch (event.optString("event")) {
            case "chatLocal" -> {
                localConsent = event.optBoolean("allowed");
                if (!localConsent) transcript.clear();
            }
            case "chatPeer" -> {
                peerConsent = event.optBoolean("allowed");
                if (!peerConsent) transcript.clear();
            }
            case "chatText" -> {
                if (!localConsent || !peerConsent) return;
                boolean local = event.optBoolean("local");
                if (transcript.size() >= 40) transcript.removeFirst();
                transcript.addLast(new Line(local, event.optString("text")));
                if (local && text != null && text.getText().toString().trim().equals(event.optString("text"))) {
                    text.setText("");
                }
            }
        }
        render();
    }

    public void reset() {
        resetConversation();
        close();
    }

    public void close() {
        if (dialog != null) dialog.dismiss();
        clearViews();
    }

    private void resetConversation() {
        localConsent = false;
        peerConsent = false;
        transcript.clear();
    }

    private void clearViews() {
        dialog = null;
        messages = null;
        status = null;
        consentButton = null;
        sendButton = null;
        text = null;
        transcriptView = null;
    }

    private void render() {
        if (dialog == null) return;
        boolean ready = localConsent && peerConsent && canConsent;
        var context = dialog.getContext();
        status.setText(ready ? R.string.session_chat_ready : !canConsent ? R.string.session_chat_wait : R.string.session_chat_consent_required);
        consentButton.setText(localConsent ? R.string.session_chat_revoke : R.string.session_chat_agree);
        consentButton.setEnabled(canConsent);
        consentButton.setAlpha(canConsent ? 1f : .55f);
        StringBuilder history = new StringBuilder();
        for (Line line : transcript) {
            if (history.length() != 0) history.append('\n');
            history.append(context.getString(line.local() ? R.string.session_chat_me : R.string.session_chat_peer, line.text()));
        }
        messages.setText(history);
        text.setEnabled(ready);
        sendButton.setEnabled(ready);
        sendButton.setAlpha(ready ? 1f : .55f);
        transcriptView.post(() -> {
            if (transcriptView != null) transcriptView.fullScroll(ScrollView.FOCUS_DOWN);
        });
    }
}
