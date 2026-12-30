package local.quietdesk.mobile;

import android.content.Intent;
import android.graphics.Color;
import android.graphics.Typeface;
import android.os.Bundle;
import android.text.Editable;
import android.text.InputType;
import android.text.TextUtils;
import android.text.TextWatcher;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputMethodManager;
import android.widget.BaseAdapter;
import android.widget.Button;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ListView;
import android.widget.TextView;
import java.util.ArrayList;
import java.util.List;
import local.quietdesk.mobile.DeviceCatalog.Filter;
import local.quietdesk.mobile.MobileUi.Icon;
import local.quietdesk.mobile.account.AccountActivity;
import local.quietdesk.mobile.account.AccountManager;
import local.quietdesk.mobile.account.DeviceDirectory;
import local.quietdesk.mobile.net.LanDiscovery.DiscoveredHost;
import local.quietdesk.mobile.storage.DeviceRecordStore;
import org.json.JSONObject;

/** Only the results recycle. Neither a keystroke nor a directory refresh
 * recreates the focused editor or moves it with the list. */
final class DevicePage {
    static final class State {
        String query = "";
        Filter filter = Filter.ALL;
        int position, top;

        void restore(Bundle saved) {
            query = saved.getString("search", "");
            try { filter = Filter.valueOf(saved.getString("filter", saved.getBoolean("nearby") ? "NEARBY" : "ALL")); }
            catch (IllegalArgumentException ignored) { filter = Filter.ALL; }
            position = saved.getInt("resultPosition");
            top = saved.getInt("resultOffset");
        }
        void save(Bundle out) {
            out.putString("search", query);
            out.putString("filter", filter.name());
            out.putInt("resultPosition", position);
            out.putInt("resultOffset", top);
        }
    }

    private final MainActivity host;
    private final State state;
    private final MobileUi ui;
    private final DeviceDirectory directory;
    private final DeviceActions actions;
    private final DeviceRecordStore store;
    private final LinearLayout filters;
    private final Button groups;
    private final TextView issue;
    private final EditText search;
    private final View clear;
    private final Rows adapter = new Rows();
    private final ListView list;
    private final LinearLayout empty;
    private final TextView emptyTitle, emptyHint;
    private final Button login;
    private List<DiscoveredHost> nearby = new ArrayList<>();
    private boolean initial = true;

    DevicePage(MainActivity host, State state, MobileUi ui, DeviceDirectory directory,
               DeviceActions actions, DeviceRecordStore store, FrameLayout container) {
        this.host = host;
        this.state = state;
        this.ui = ui;
        this.directory = directory;
        this.actions = actions;
        this.store = store;
        LinearLayout extras = ui.vertical();
        LinearLayout root = new LinearLayout(host) {
            @Override protected void onMeasure(int width, int height) {
                int room = MeasureSpec.getSize(height);
                extras.setVisibility(room < dp(236) && MeasureSpec.getMode(height) != MeasureSpec.UNSPECIFIED
                        ? GONE : VISIBLE);
                super.onMeasure(width, height);
            }
        };
        root.setOrientation(LinearLayout.VERTICAL);
        int inset = dp(18);
        root.setPadding(inset, 0, inset, 0);
        root.setFocusableInTouchMode(true);
        boolean narrow = host.getResources().getConfiguration().screenHeightDp < 460;
        LinearLayout heading = ui.horizontal();
        TextView title = ui.text(text(R.string.devices), 28, ui.text, true);
        title.setAccessibilityHeading(true);
        heading.addView(title, new LinearLayout.LayoutParams(0, -2, 1));
        heading.addView(icon(Icon.CLIPBOARD, R.string.paste_invite, host::pasteInvitation));
        heading.addView(icon(Icon.HELP, R.string.connect_help, host::connectionHelp));
        if (!narrow) root.addView(heading, new LinearLayout.LayoutParams(-1, dp(58)));

        LinearLayout query = ui.horizontal();
        query.setBackground(ui.background(ui.surface, 15, ui.line));
        query.setPaddingRelative(dp(13), 0, dp(2), 0);
        query.addView(ui.iconView(Icon.SEARCH, 19, ui.muted));
        search = ui.input(text(R.string.devices_search), state.query, InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        search.setImeOptions(EditorInfo.IME_ACTION_SEARCH | EditorInfo.IME_FLAG_NO_EXTRACT_UI);
        search.setContentDescription(text(R.string.devices_search));
        search.setTextSize(15);
        search.setSingleLine();
        search.setSaveEnabled(false);
        search.setBackground(null);
        search.setPaddingRelative(dp(8), 0, 0, 0);
        search.setSelection(search.length());
        search.setOnEditorActionListener((view, action, event) -> {
            if (action != EditorInfo.IME_ACTION_SEARCH) return false;
            host.getSystemService(InputMethodManager.class).hideSoftInputFromWindow(view.getWindowToken(), 0);
            return true;
        });
        query.addView(search, new LinearLayout.LayoutParams(0, dp(48), 1));
        clear = icon(Icon.CLOSE, R.string.devices_clear, () -> search.setText(""));
        clear.setVisibility(state.query.isEmpty() ? View.INVISIBLE : View.VISIBLE);
        query.addView(clear);
        if (narrow) {
            LinearLayout compact = ui.horizontal();
            compact.addView(query, new LinearLayout.LayoutParams(0, -2, 1));
            compact.addView(icon(Icon.CLIPBOARD, R.string.paste_invite, host::pasteInvitation));
            compact.addView(icon(Icon.HELP, R.string.connect_help, host::connectionHelp));
            gap(root, compact, 6);
        } else gap(root, query, 3);

        LinearLayout quick = ui.horizontal();
        quick.addView(quick(Icon.SCAN, R.string.devices_scan, R.string.scan_connect, true, host::startQrScan));
        quick.addView(quick(Icon.MONITOR, R.string.devices_id, R.string.connect_id, false, host::connectById));
        quick.addView(quick(Icon.PLUS, R.string.devices_new, R.string.new_connection, false, host::openManualEditor));
        root.addView(extras);
        gap(extras, quick, 10);
        filters = ui.horizontal();
        filters.setPadding(dp(3), dp(3), dp(3), dp(3));
        filters.setBackground(ui.background(ui.tint, 13, 0));
        int[] names = {R.string.devices_all, R.string.devices_account, R.string.devices_saved, R.string.devices_near};
        for (Filter filter : Filter.values()) {
            Button item = ui.button(text(names[filter.ordinal()]), false);
            item.setPadding(dp(1), dp(4), dp(1), dp(4));
            item.setTextSize(13);
            item.setMinimumWidth(0);
            item.setMinWidth(0);
            item.setMinimumHeight(dp(40));
            item.setMinHeight(dp(40));
            item.setOnClickListener(v -> {
                if (state.filter != filter) {
                    state.filter = filter;
                    chooseSource();
                    reload(true);
                }
            });
            filters.addView(item, new LinearLayout.LayoutParams(0, -2, 1));
        }
        chooseSource();
        gap(extras, filters, 10);
        groups = ui.button(text(R.string.devices_groups), false);
        groups.setOnClickListener(v -> directory.openGroups(ui, AccountManager.get(host).state().optJSONArray("devices")));
        gap(extras, groups, 8);
        issue = ui.text("", 13, ui.muted, false);
        issue.setMaxLines(2);
        gap(extras, issue, 4);
        FrameLayout results = new FrameLayout(host);
        list = new ListView(host);
        list.setAdapter(adapter);
        list.setDivider(null);
        list.setSelector(new android.graphics.drawable.ColorDrawable(Color.TRANSPARENT));
        list.setItemsCanFocus(true);
        list.setVerticalScrollBarEnabled(false);
        list.setPadding(0, 0, 0, dp(8));
        list.setClipToPadding(false);
        results.addView(list);
        empty = ui.vertical();
        empty.setPadding(dp(16), dp(17), dp(16), dp(17));
        empty.setBackground(ui.background(ui.surface, 17, ui.line));
        empty.addView(ui.iconView(Icon.MONITOR, 23, ui.brand), new LinearLayout.LayoutParams(dp(25), dp(25)));
        emptyTitle = ui.text("", 16, ui.text, true);
        emptyHint = ui.text("", 14, ui.muted, false);
        gap(empty, emptyTitle, 10);
        gap(empty, emptyHint, 5);
        login = ui.button(text(R.string.devices_sign_in), true);
        login.setOnClickListener(v -> host.startActivity(new Intent(host, AccountActivity.class)));
        gap(empty, login, 13);
        android.widget.ScrollView placeholder = new android.widget.ScrollView(host);
        placeholder.addView(empty);
        placeholder.setPadding(0, dp(12), 0, dp(8));
        results.addView(placeholder);
        list.setEmptyView(placeholder);
        LinearLayout.LayoutParams space = new LinearLayout.LayoutParams(-1, 0, 1);
        space.topMargin = dp(9);
        root.addView(results, space);
        container.addView(root, new FrameLayout.LayoutParams(
                host.getResources().getConfiguration().screenWidthDp > 690 ? dp(680) : -1, -1, Gravity.CENTER_HORIZONTAL));
        search.addTextChangedListener(new TextWatcher() {
            public void beforeTextChanged(CharSequence s, int start, int count, int after) {}
            public void onTextChanged(CharSequence s, int start, int before, int count) {}
            public void afterTextChanged(Editable text) {
                state.query = text.toString();
                clear.setVisibility(text.length() == 0 ? View.INVISIBLE : View.VISIBLE);
                reload(true);
            }
        });
        root.requestFocus();
    }

    private int dp(int n) { return ui.dp(n); }
    private String text(int id) { return host.getString(id); }
    private void gap(LinearLayout parent, View child, int size) {
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(-1, -2);
        params.topMargin = dp(size);
        parent.addView(child, params);
    }
    private ImageView icon(Icon mark, int label, Runnable click) {
        ImageView v = ui.iconButton(mark, text(label));
        v.setLayoutParams(new LinearLayout.LayoutParams(dp(48), dp(48)));
        v.setOnClickListener(ignored -> click.run());
        return v;
    }
    private View quick(Icon mark, int label, int description, boolean primary, Runnable click) {
        LinearLayout item = ui.horizontal();
        item.setGravity(Gravity.CENTER);
        item.setFocusable(true);
        item.setContentDescription(text(description));
        item.setPadding(dp(4), dp(7), dp(4), dp(7));
        item.setMinimumHeight(dp(50));
        item.setBackground(ui.ripple(primary ? MobileUi.BLUE : ui.surface, 14, primary ? MobileUi.BLUE : ui.line));
        item.addView(ui.iconView(mark, 18, primary ? Color.WHITE : ui.brand), new LinearLayout.LayoutParams(dp(18), dp(18)));
        TextView title = ui.text(text(label), 14, primary ? Color.WHITE : ui.text, true);
        title.setGravity(Gravity.CENTER);
        title.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        LinearLayout.LayoutParams caption = new LinearLayout.LayoutParams(-2, -2);
        caption.setMarginStart(dp(6));
        item.addView(title, caption);
        item.setOnClickListener(v -> click.run());
        LinearLayout.LayoutParams box = new LinearLayout.LayoutParams(0, -2, 1);
        if (!primary) box.setMarginStart(dp(8));
        item.setLayoutParams(box);
        return item;
    }
    private void chooseSource() {
        for (int i = 0; i < filters.getChildCount(); i++) {
            Button b = (Button) filters.getChildAt(i);
            boolean chosen = i == state.filter.ordinal();
            b.setSelected(chosen);
            b.setTypeface(chosen ? Typeface.DEFAULT_BOLD : Typeface.DEFAULT);
            b.setTextColor(chosen ? ui.brand : ui.muted);
            b.setBackground(ui.ripple(chosen ? ui.surface : Color.TRANSPARENT, 10, 0));
        }
    }

    void update(List<DiscoveredHost> items) {
        nearby = items;
        reload(false);
    }

    void rememberScroll() {
        if (list.getChildCount() == 0) return;
        state.position = list.getFirstVisiblePosition();
        state.top = list.getChildAt(0).getTop() - list.getPaddingTop();
    }

    private void reload(boolean reset) {
        JSONObject snapshot = AccountManager.get(host).state();
        boolean accountFilter = state.filter == Filter.ACCOUNT;
        boolean loggedOut = accountFilter && !"loggedIn".equals(snapshot.optString("phase"));
        boolean querying = !state.query.trim().isEmpty();
        groups.setVisibility(accountFilter && directory.available() ? View.VISIBLE : View.GONE);
        issue.setText(directory.issue());
        issue.setVisibility(accountFilter && !directory.issue().isEmpty() ? View.VISIBLE : View.GONE);
        emptyTitle.setText(loggedOut ? R.string.devices_login : querying ? R.string.devices_nomatch :
                accountFilter ? R.string.devices_none_account : state.filter == Filter.NEARBY ? R.string.devices_none_near : R.string.devices_none);
        emptyHint.setText(loggedOut || accountFilter && !querying ? R.string.devices_account_hint :
                querying ? R.string.devices_nomatch_hint : state.filter == Filter.NEARBY ? R.string.devices_near_hint : R.string.devices_start);
        login.setVisibility(loggedOut ? View.VISIBLE : View.GONE);
        List<DeviceCatalog.Row> next = new DeviceCatalog(host, directory, store, nearby, snapshot, state.query, state.filter).rows();
        if (reset) { state.position = 0; state.top = 0; }
        if (!initial && !reset && adapter.rows.equals(next)) return;
        if (!initial && !reset) rememberScroll();
        adapter.rows = next;
        adapter.notifyDataSetChanged();
        if (!next.isEmpty()) list.setSelectionFromTop(Math.min(next.size()-1, state.position), state.top);
        initial = false;
    }

    private final class Rows extends BaseAdapter {
        private List<DeviceCatalog.Row> rows = new ArrayList<>();
        @Override public int getCount() { return rows.size(); }
        @Override public DeviceCatalog.Row getItem(int i) { return rows.get(i); }
        @Override public long getItemId(int i) { return i; }
        @Override public View getView(int i, View recycled, ViewGroup parent) {
            Tile tile = recycled == null ? new Tile() : (Tile) recycled.getTag();
            tile.bind(getItem(i));
            return tile.root;
        }
    }

    private final class Tile {
        final LinearLayout root = ui.horizontal();
        final LinearLayout primary = ui.horizontal();
        final TextView title = ui.text("", 16, ui.text, true);
        final TextView subtitle = ui.text("", 13, ui.muted, false);
        final ImageView more = ui.iconButton(Icon.MORE, "");
        final ImageView mark = ui.iconView(Icon.MONITOR, 21, ui.brand);
        Tile() {
            root.setTag(this);
            root.setPadding(0, 0, 0, dp(7));
            LinearLayout card = ui.horizontal();
            card.setBackground(ui.background(ui.surface, 16, ui.line));
            primary.setPaddingRelative(dp(13), dp(12), 0, dp(12));
            primary.setMinimumHeight(dp(69));
            primary.setFocusable(true);
            primary.setBackground(ui.ripple(Color.TRANSPARENT, 16, 0));
            mark.setBackground(ui.background(ui.tint, 11, 0));
            primary.addView(mark, new LinearLayout.LayoutParams(dp(40), dp(40)));
            LinearLayout copy = ui.vertical();
            title.setMaxLines(1);
            subtitle.setMaxLines(2);
            title.setEllipsize(TextUtils.TruncateAt.END);
            subtitle.setEllipsize(TextUtils.TruncateAt.END);
            copy.addView(title);
            gap(copy, subtitle, 4);
            LinearLayout.LayoutParams box = new LinearLayout.LayoutParams(0, -2, 1);
            box.setMarginStart(dp(11));
            primary.addView(copy, box);
            card.addView(primary, new LinearLayout.LayoutParams(0, -2, 1));
            card.addView(more, new LinearLayout.LayoutParams(dp(48), dp(48)));
            root.addView(card, new LinearLayout.LayoutParams(-1, -2));
        }
        void bind(DeviceCatalog.Row row) {
            DeviceActions.Entry item = row.device();
            title.setText(item.title());
            subtitle.setText(item.subtitle());
            subtitle.setTextColor(row.online() ? ui.success : ui.muted);
            primary.setContentDescription(item.title() + ", " + item.subtitle());
            primary.setOnClickListener(v -> actions.connect(item, ConnectionMode.DESKTOP));
            more.setContentDescription(host.getString(R.string.device_actions, item.title()));
            more.setOnClickListener(v -> actions.more(item));
        }
    }
}
