package local.quietdesk.mobile.session;

import android.graphics.Typeface;
import android.text.InputFilter;
import android.text.InputType;
import android.view.Gravity;
import android.view.View;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.TextView;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.R;

/** Native, touch-sized bindings. The editor never injects keys into the viewer. */
final class GameKeyPicker extends LinearLayout {
    static final int[] ROLES = {R.string.keys_front, R.string.keys_left, R.string.keys_back,
            R.string.keys_right, R.string.keys_turn_left, R.string.keys_turn_right};
    private static final String[][] SETS = {
            "Q W E R T Y U I O P A S D F G H J K L Z X C V B N M".split(" "),
            "1 2 3 4 5 6 7 8 9 0".split(" "),
            {"LEFT", "UP", "DOWN", "RIGHT"}
    };
    private final SessionActivity host;
    private final MobileUi ui;
    private final GameTouchKeys.Draft draft;
    private final TextView status;
    private final Button[] slots = new Button[6];
    private final LinearLayout palette;
    private final LinearLayout modes;
    private final LinearLayout importer;
    private final EditText legacy;
    private final Button save;
    private final Runnable dirty;

    GameKeyPicker(SessionActivity host, GameTouchKeys.Draft draft, Runnable dirty, Runnable apply) {
        super(host);
        this.host = host;
        this.ui = new MobileUi(host);
        this.draft = draft;
        this.dirty = dirty;
        setOrientation(VERTICAL);
        setBackground(ui.background(ui.surface, 16, ui.line));
        setPadding(ui.dp(10), ui.dp(12), ui.dp(10), ui.dp(12));
        addView(ui.text(t(R.string.keys_prompt), 14, ui.muted, false));
        LinearLayout row = null;
        for (int i = 0; i < slots.length; i++) {
            if (i % 3 == 0) { row = ui.horizontal(); addView(row); }
            int index = i;
            Button slot = cell();
            slot.setTag("action-" + i);
            slot.setOnClickListener(v -> {
                draft.role = index;
                update(host.getString(R.string.keys_select, t(ROLES[index])));
            });
            row.addView(slot, weight());
            slots[i] = slot;
        }
        status = ui.text("", 14, ui.text, true);
        status.setPadding(0, ui.dp(12), 0, ui.dp(8));
        status.setAccessibilityLiveRegion(ACCESSIBILITY_LIVE_REGION_POLITE);
        addView(status);
        modes = ui.horizontal();
        addView(modes);
        int[] categories = {R.string.keys_letter, R.string.keys_number, R.string.keys_direction};
        for (int i = 0; i < categories.length; ++i) {
            int index = i;
            Button button = cell();
            button.setText(t(categories[i]));
            button.setOnClickListener(v -> { draft.category = index; palette(); });
            modes.addView(button, weight());
        }
        palette = ui.vertical();
        addView(palette);
        save = ui.button(t(R.string.keys_apply), true);
        save.setOnClickListener(v -> { if (draft.modified()) apply.run(); });
        spaced(save);
        LinearLayout reset = ui.horizontal();
        Button defaults = cell(), importButton = cell();
        defaults.setText(t(R.string.session_game_default));
        defaults.setOnClickListener(v -> replace(GameTouchKeys.DEFAULT));
        importButton.setText(t(R.string.keys_import));
        importButton.setOnClickListener(v -> {
            draft.importing = !draft.importing;
            showImporter();
        });
        reset.addView(defaults, weight());
        reset.addView(importButton, weight());
        addView(reset);
        importer = ui.vertical();
        spaced(importer);
        importer.addView(ui.text(t(R.string.session_game_help), 13, ui.muted, false));
        legacy = ui.input(GameTouchKeys.DEFAULT, draft.text,
                InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_CAP_CHARACTERS | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        legacy.setFilters(new InputFilter[]{new InputFilter.LengthFilter(64)});
        legacy.setSaveEnabled(false);
        legacy.addTextChangedListener(new android.text.TextWatcher() {
            @Override public void beforeTextChanged(CharSequence s, int start, int count, int after) {}
            @Override public void onTextChanged(CharSequence s, int start, int before, int count) {}
            @Override public void afterTextChanged(android.text.Editable s) { draft.text = s.toString(); }
        });
        importer.addView(legacy);
        Button load = ui.button(t(R.string.session_game_import), false);
        load.setOnClickListener(v -> replace(legacy.getText().toString()));
        importer.addView(load);
        showImporter();
        update(host.getString(R.string.keys_select, t(ROLES[draft.role])));
    }

    private String t(int id) { return host.getString(id); }

    private void showImporter() {
        importer.setVisibility(draft.importing ? VISIBLE : GONE);
    }

    private void replace(String keys) {
        if (!draft.replace(keys)) { legacy.setError(t(R.string.session_game_invalid)); return; }
        draft.importing = false;
        showImporter();
        var keyboard = host.getSystemService(android.view.inputmethod.InputMethodManager.class);
        if (keyboard != null) keyboard.hideSoftInputFromWindow(legacy.getWindowToken(), 0);
        legacy.clearFocus();
        update(draft.modified() ? t(R.string.keys_save_first) : host.getString(R.string.keys_select, t(ROLES[draft.role])));
    }

    private void update(String message) {
        status.setText(message);
        for (int i = 0; i < slots.length; i++) {
            slots[i].setText(t(ROLES[i]) + "\n" + display(host, draft.key(i)));
            slots[i].setContentDescription(t(ROLES[i]) + " · " + draft.key(i));
            style(slots[i], draft.role == i, false);
        }
        palette();
        save.setEnabled(draft.modified());
        save.setAlpha(draft.modified() ? 1f : .55f);
        dirty.run();
    }

    private void palette() {
        for (int i = 0; i < modes.getChildCount(); i++) style((Button) modes.getChildAt(i), i == draft.category, true);
        palette.removeAllViews();
        int width = host.panel.operationsPanel.getWidth();
        if (width <= 0) width = getResources().getDisplayMetrics().widthPixels;
        int columns = Math.max(2, Math.min(6, (width - ui.dp(48)) / ui.dp(49)));
        String[] choices = SETS[draft.category];
        columns = Math.min(choices.length, columns);
        LinearLayout row = null;
        for (int i = 0; i < choices.length; ++i) {
            if (i % columns == 0) { row = ui.horizontal(); palette.addView(row); }
            row.addView(key(choices[i]), weight());
        }
        if (row != null) while (row.getChildCount() < columns) row.addView(new View(host), weight());
        palette.addView(key("SPACE"), margins());
    }

    private Button key(String key) {
        Button button = cell();
        button.setTag("key-" + key);
        button.setTextSize(16);
        button.setText(display(host, key));
        int assigned = draft.owner(key);
        button.setContentDescription(key + (assigned < 0 ? "" : " · " + host.getString(R.string.keys_in_use, t(ROLES[assigned]))));
        style(button, assigned == draft.role, assigned >= 0);
        button.setOnClickListener(v -> {
            int previous = draft.assign(key);
            String role = t(ROLES[draft.role]);
            update(previous >= 0 && previous != draft.role ? host.getString(R.string.keys_swap, role, t(ROLES[previous]))
                    : host.getString(R.string.keys_updated, role, display(host, key)));
        });
        return button;
    }

    static String display(android.content.Context context, String key) {
        return switch (key) {
            case "UP" -> "↑";
            case "DOWN" -> "↓";
            case "LEFT" -> "←";
            case "RIGHT" -> "→";
            case "SPACE" -> context.getString(R.string.keys_space);
            default -> key;
        };
    }

    private Button cell() {
        Button button = ui.button("", false);
        button.setTypeface(Typeface.DEFAULT_BOLD);
        button.setPadding(ui.dp(2), ui.dp(6), ui.dp(2), ui.dp(6));
        button.setMinHeight(ui.dp(44));
        button.setMinimumHeight(ui.dp(44));
        button.setMinimumWidth(0);
        button.setMinWidth(0);
        button.setGravity(Gravity.CENTER);
        button.setSingleLine(false);
        return button;
    }

    private void style(Button button, boolean selected, boolean marked) {
        button.setSelected(selected);
        button.setTextColor(selected ? 0xffffffff : marked ? ui.brand : ui.text);
        button.setBackground(ui.ripple(selected ? MobileUi.BLUE : marked ? ui.tint : ui.surface, 10,
                selected ? MobileUi.BLUE : ui.line));
    }

    private LayoutParams margins() {
        LayoutParams layout = new LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT);
        layout.setMargins(ui.dp(2), ui.dp(3), ui.dp(2), ui.dp(3));
        return layout;
    }

    private LayoutParams weight() {
        var layout = margins();
        layout.gravity = Gravity.TOP;
        layout.width = 0;
        layout.weight = 1;
        return layout;
    }

    private void spaced(View child) {
        var layout = margins();
        layout.topMargin = ui.dp(10);
        addView(child, layout);
    }
}
