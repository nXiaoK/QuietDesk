package local.quietdesk.mobile.session;

import android.annotation.TargetApi;
import android.content.Context;
import android.os.Build;
import android.text.Editable;
import android.text.InputType;
import android.text.TextWatcher;
import android.view.KeyEvent;
import android.view.inputmethod.BaseInputConnection;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.view.inputmethod.InputConnectionWrapper;
import android.view.inputmethod.TextAttribute;
import android.widget.EditText;

import java.util.function.BooleanSupplier;
import java.util.function.IntConsumer;

class RemoteImeInput extends EditText {
    private static final String SENTINEL = "\u200B";

    interface Commit {
        void send(String text, boolean submitReturn, boolean composed);
    }

    private final BooleanSupplier canForward;
    private final Commit commit;
    private final IntConsumer tapKey;
    private boolean resetting;
    private boolean hadComposition;
    private int batchDepth;
    private final Runnable flushText = () -> flush(false);

    RemoteImeInput(Context context, BooleanSupplier canForward, Commit commit, IntConsumer tapKey) {
        super(context);
        this.canForward = canForward;
        this.commit = commit;
        this.tapKey = tapKey;
        setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_NO);
        setImeOptions(EditorInfo.IME_FLAG_NO_FULLSCREEN | EditorInfo.IME_FLAG_NO_EXTRACT_UI | EditorInfo.IME_ACTION_NONE);
        setInputType(InputType.TYPE_CLASS_TEXT);
        discard();
        setOnFocusChangeListener((view, focused) -> {
            if (!focused) discard();
        });
        setOnKeyListener((view, key, event) -> {
            if (!canForward.getAsBoolean() || hasComposition() || event.getAction() != KeyEvent.ACTION_DOWN) return false;
            if (key == KeyEvent.KEYCODE_DEL) {
                tapKey.accept(0x33);
                return true;
            }
            if (key == KeyEvent.KEYCODE_ENTER) {
                flush(true);
                return true;
            }
            return false;
        });
        addTextChangedListener(new TextWatcher() {
            @Override
            public void beforeTextChanged(CharSequence text, int start, int count, int after) {
                if (!resetting) hadComposition |= hasComposition();
            }

            @Override
            public void onTextChanged(CharSequence text, int start, int before, int count) {}

            @Override
            public void afterTextChanged(Editable text) {
                if (!resetting) scheduleFlush();
            }
        });
    }

    @Override
    public InputConnection onCreateInputConnection(EditorInfo attributes) {
        InputConnection connection = super.onCreateInputConnection(attributes);
        if (connection == null) return null;
        batchDepth = 0;
        return Build.VERSION.SDK_INT >= 33 ? new StyledConnection(connection) : new TrackingConnection(connection);
    }

    private class TrackingConnection extends InputConnectionWrapper {
        TrackingConnection(InputConnection connection) {
            super(connection, false);
        }

        @Override
        public boolean beginBatchEdit() {
            boolean begun = super.beginBatchEdit();
            if (begun) batchDepth++;
            return begun;
        }

        @Override
        public boolean endBatchEdit() {
            boolean nested = super.endBatchEdit();
            if (batchDepth > 0) batchDepth--;
            if (batchDepth == 0) scheduleFlush();
            return nested;
        }

        @Override
        public boolean setComposingText(CharSequence text, int cursorPosition) {
            boolean changed = super.setComposingText(text, cursorPosition);
            if (changed) hadComposition |= hasComposition();
            return changed;
        }

        @Override
        public boolean commitText(CharSequence text, int cursorPosition) {
            hadComposition |= hasComposition();
            return super.commitText(text, cursorPosition);
        }

        @Override
        public boolean finishComposingText() {
            hadComposition |= hasComposition();
            boolean finished = super.finishComposingText();
            if (finished) scheduleFlush();
            return finished;
        }
    }

    @TargetApi(33)
    private final class StyledConnection extends TrackingConnection {
        StyledConnection(InputConnection connection) {
            super(connection);
        }

        @Override
        public boolean setComposingText(CharSequence text, int cursorPosition, TextAttribute attributes) {
            boolean changed = super.setComposingText(text, cursorPosition, attributes);
            if (changed) hadComposition |= hasComposition();
            return changed;
        }

        @Override
        public boolean commitText(CharSequence text, int cursorPosition, TextAttribute attributes) {
            hadComposition |= hasComposition();
            return super.commitText(text, cursorPosition, attributes);
        }
    }

    private boolean hasComposition() {
        return BaseInputConnection.getComposingSpanStart(getText()) != -1;
    }

    private void scheduleFlush() {
        // TextWatcher can run before the IME has installed or cleared the composing span.
        removeCallbacks(flushText);
        if (batchDepth == 0) post(flushText);
    }

    void flush(boolean submitReturn) {
        if (!canForward.getAsBoolean() || batchDepth != 0) return;
        if (hasComposition()) {
            hadComposition = true;
            return;
        }
        String raw = getText().toString();
        boolean composed = hadComposition;
        String committed = raw.startsWith(SENTINEL) ? raw.substring(SENTINEL.length()) : raw;
        if (!raw.equals(SENTINEL)) {
            discard();
        } else {
            hadComposition = false;
        }
        if (!committed.isEmpty()) {
            commit.send(committed, submitReturn, composed);
        } else if (submitReturn) {
            tapKey.accept(0x24);
        } else if (raw.isEmpty() && !composed) {
            tapKey.accept(0x33);
        }
    }

    void discard() {
        removeCallbacks(flushText);
        hadComposition = false;
        resetting = true;
        setText(SENTINEL);
        setSelection(SENTINEL.length());
        resetting = false;
    }
}
