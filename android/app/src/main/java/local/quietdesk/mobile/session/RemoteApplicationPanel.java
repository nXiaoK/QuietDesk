package local.quietdesk.mobile.session;

import local.quietdesk.mobile.MobileUi;
import android.app.Activity;
import android.app.AlertDialog;
import android.app.Dialog;
import android.content.Context;
import android.content.SharedPreferences;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.drawable.ColorDrawable;
import android.os.Handler;
import android.os.Looper;
import android.text.Editable;
import android.text.TextUtils;
import android.text.TextWatcher;
import android.util.Base64;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.Window;
import android.view.WindowManager;
import android.widget.BaseAdapter;
import android.widget.EditText;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ListView;
import android.widget.TextView;
import android.widget.Toast;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Locale;
import java.util.Set;
import java.util.UUID;
import java.util.function.BooleanSupplier;
import java.util.function.Predicate;

import local.quietdesk.mobile.MobileStrings;
import local.quietdesk.mobile.R;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/** All live window IDs, labels and images belong to one in-memory catalog. */
final class RemoteApplicationPanel {
    private record Row(JSONObject app, JSONObject window) {
        boolean requiresRestore() {
            if (window != null) return window.optBoolean("requiresRestore");
            JSONArray windows = app.optJSONArray("windows");
            if (windows == null || windows.length() == 0) return false;
            for (int i = 0; i < windows.length(); i++) {
                JSONObject item = windows.optJSONObject(i);
                if (item == null || !item.optBoolean("requiresRestore")) return false;
            }
            return true;
        }
    }

    private final Activity context;
    private final Predicate<String> send;
    private final BooleanSupplier mayLaunch;
    private final Runnable onTransition;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final Set<String> favorites = new HashSet<>();
    private final HashMap<String, Bitmap> previews = new HashMap<>();
    private final ArrayList<Row> rows = new ArrayList<>();
    private final Adapter adapter = new Adapter();
    private String favoriteKey;
    private String listId, pending;
    private JSONObject selection;
    private boolean waiting;
    private boolean applicationOnly;
    private JSONArray catalog;
    private Dialog dialog;
    private AlertDialog launchPrompt;
    private LinearLayout tabs;
    private ListView list;
    private TextView status, close, refresh, desktop, hint;
    private EditText search;
    private int filter;
    private final Runnable listTimeout = () -> {
        if (dialog != null && listId != null && catalog == null) {
            discardCatalog(true);
            showStatus(R.string.remote_apps_timeout);
            refresh.setEnabled(true);
        }
    };

    RemoteApplicationPanel(Activity context, Predicate<String> send, BooleanSupplier mayLaunch, Runnable onTransition) {
        this.context = context;
        this.send = send;
        this.mayLaunch = mayLaunch;
        this.onTransition = onTransition;
    }

    private int dp(int n) { return SessionWidgets.dp(context, n); }
    private String text(int key) { return context.getString(key); }
    private SharedPreferences preferences() {
        return context.getSharedPreferences("quietdesk_remote_app_favorites", Context.MODE_PRIVATE);
    }

    void identify(String hostId, boolean only) {
        reset();
        applicationOnly = only;
        if (hostId.isEmpty()) return;
        favoriteKey = UUID.nameUUIDFromBytes(hostId.getBytes(StandardCharsets.UTF_8)).toString();
        favorites.addAll(preferences().getStringSet(favoriteKey, java.util.Collections.emptySet()));
    }

    boolean needsSelection() { return applicationOnly && selection == null; }
    boolean scoped() { return applicationOnly || selection != null || busy(); }
    boolean busy() { return pending != null || waiting; }
    boolean unfocused() { return selection != null && !selection.optBoolean("focused"); }
    boolean blocksInput() { return needsSelection() || busy() || unfocused() || dialog != null; }
    String name() { return selection == null ? "" : selection.optString("name"); }

    void reset() {
        applicationOnly = false;
        pending = null;
        selection = null;
        waiting = false;
        favorites.clear();
        favoriteKey = null;
        discardCatalog(false);
        hide();
    }

    void hide() {
        if (launchPrompt != null) launchPrompt.dismiss();
        if (dialog != null) dialog.dismiss();
    }

    void permissionChanged(boolean mayView) {
        if (!mayView) hide();
        else if (dialog != null) {
            if (!mayLaunch.getAsBoolean() && launchPrompt != null) launchPrompt.dismiss();
            adapter.notifyDataSetChanged();
        }
    }

    private TextView action(int title, Runnable run) {
        TextView label = SessionWidgets.text(context, text(title), 15, 0xff8cbaff, true);
        label.setGravity(Gravity.CENTER);
        label.setPadding(dp(10), 0, dp(10), 0);
        label.setMinimumHeight(dp(44));
        label.setOnClickListener(v -> run.run());
        label.setAccessibilityDelegate(new View.AccessibilityDelegate() {
            @Override public void onInitializeAccessibilityNodeInfo(View v, android.view.accessibility.AccessibilityNodeInfo info) {
                super.onInitializeAccessibilityNodeInfo(v, info);
                info.setClassName(android.widget.Button.class.getName());
            }
        });
        return label;
    }

    void show() {
        if (busy() || dialog != null || context.isFinishing()) return;
        filter = 0;
        Dialog panel = new Dialog(context);
        dialog = panel;
        panel.requestWindowFeature(Window.FEATURE_NO_TITLE);
        LinearLayout root = SessionWidgets.column(context);
        root.setPadding(dp(16), dp(10), dp(16), dp(12));
        root.setBackground(SessionWidgets.shape(context, 0xff202025, 20));
        LinearLayout top = new LinearLayout(context);
        top.setGravity(Gravity.CENTER_VERTICAL);
        TextView heading = SessionWidgets.text(context, text(applicationOnly ? R.string.remote_apps_only : R.string.remote_apps),
                18, SessionPalette.LABEL, true);
        heading.setAccessibilityHeading(true);
        top.addView(heading, new LinearLayout.LayoutParams(0, -2, 1));
        refresh = action(R.string.remote_apps_refresh, this::refresh);
        if (needsSelection()) {
            // User cancellation ends the connection. Programmatic dismissal on selection or backgrounding does not.
            panel.setCanceledOnTouchOutside(false);
            panel.setOnCancelListener(ignored -> {
                if (dialog == panel && needsSelection()) context.finish();
            });
            close = action(R.string.disconnect, panel::cancel);
        } else {
            close = action(R.string.remote_apps_close, panel::dismiss);
        }
        top.addView(refresh);
        top.addView(close);
        root.addView(top);

        desktop = action(R.string.remote_apps_desktop, () -> choose(null, null));
        desktop.setBackground(SessionWidgets.shape(context, SessionPalette.SEGMENT_TRACK, 10));
        desktop.setVisibility(applicationOnly || selection == null ? View.GONE : View.VISIBLE);
        root.addView(desktop, new LinearLayout.LayoutParams(-1, -2));
        tabs = SessionWidgets.column(context);
        tabs.setPadding(0, dp(8), 0, dp(6));
        root.addView(tabs);

        search = new EditText(context);
        search.setHint(R.string.remote_apps_search);
        search.setTextColor(SessionPalette.LABEL);
        search.setHintTextColor(SessionPalette.SECONDARY);
        search.setTextSize(15);
        search.setBackground(SessionWidgets.shape(context, 0xff303034, 9));
        search.setPadding(dp(12), dp(8), dp(12), dp(8));
        search.setSingleLine(true);
        search.setImeOptions(android.view.inputmethod.EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING);
        search.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        search.setSaveEnabled(false);
        root.addView(search, new LinearLayout.LayoutParams(-1, dp(44)));
        search.addTextChangedListener(new TextWatcher() {
            public void beforeTextChanged(CharSequence s, int start, int count, int after) {}
            public void onTextChanged(CharSequence s, int start, int before, int count) {}
            public void afterTextChanged(Editable s) { render(); }
        });
        status = SessionWidgets.text(context, "", 14, SessionPalette.SEGMENT_IDLE, false);
        status.setGravity(Gravity.CENTER);
        status.setPadding(0, dp(12), 0, dp(8));
        status.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        root.addView(status);
        list = new ListView(context);
        list.setDivider(null);
        list.setAdapter(adapter);
        list.setOnItemClickListener((parent, view, index, id) -> {
            if (!busy() && index < rows.size()) select(rows.get(index));
        });
        root.addView(list, new LinearLayout.LayoutParams(-1, 0, 1));
        hint = SessionWidgets.text(context, "", 12, SessionPalette.SEGMENT_IDLE, false);
        hint.setPadding(0, dp(8), 0, 0);
        root.addView(hint);
        setFilter(0);
        panel.setContentView(root);
        panel.setOnDismissListener(d -> {
            if (dialog != panel) return;
            discardCatalog(pending == null);
            list.setAdapter(null);
            dialog = null;
            tabs = null;
            list = null;
            status = close = refresh = desktop = hint = null;
            search = null;
            onTransition.run();
        });
        Window window = panel.getWindow();
        window.setBackgroundDrawable(new ColorDrawable(android.graphics.Color.TRANSPARENT));
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        window.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_STATE_ALWAYS_HIDDEN
                | WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE);
        panel.show();
        resize();
        refresh();
    }

    void resize() {
        if (dialog == null) return;
        var config = context.getResources().getConfiguration();
        int width = Math.min(520, Math.max(260, config.screenWidthDp - 18));
        int height = Math.min(640, Math.max(230, config.screenHeightDp - 18));
        dialog.getWindow().setLayout(dp(width), dp(height));
        hint.setVisibility(height >= 430 ? View.VISIBLE : View.GONE);
    }

    private void setFilter(int value) {
        filter = value;
        tabs.removeAllViews();
        tabs.addView(SessionWidgets.segments(context, new String[] {
                text(R.string.remote_apps_list), text(R.string.remote_apps_window), text(R.string.remote_apps_favorites)
        }, filter, this::setFilter), new LinearLayout.LayoutParams(-1, dp(44)));
        hint.setText(filter == 1 ? R.string.remote_apps_window_hint : R.string.remote_apps_hint);
        render();
    }

    private void showStatus(int message) {
        if (dialog == null) return;
        status.setVisibility(message == 0 ? View.GONE : View.VISIBLE);
        if (message != 0) status.setText(message);
    }

    private boolean request(String operation, String id, JSONObject app, JSONObject window) {
        try {
            JSONObject req = new JSONObject().put("operation", operation).put("id", id);
            if (app != null) req.put("applicationID", app.getString("id")).put("activate", mayLaunch.getAsBoolean());
            if (window != null) req.put("windowID", window.getString("id"));
            return send.test(new JSONObject().put("op", "remoteApplication").put("request", req).toString());
        } catch (JSONException e) { return false; }
    }

    private void discardCatalog(boolean notify) {
        handler.removeCallbacks(listTimeout);
        if (notify && listId != null) request("dismiss", listId, null, null);
        listId = null;
        catalog = null;
        previews.clear();
        rows.clear();
        adapter.notifyDataSetChanged();
    }

    private void refresh() {
        if (dialog == null || busy()) return;
        discardCatalog(true);
        listId = UUID.randomUUID().toString();
        if (!request("list", listId, null, null)) {
            showStatus(R.string.remote_apps_failed);
            return;
        }
        refresh.setEnabled(false);
        showStatus(R.string.remote_apps_loading);
        handler.postDelayed(listTimeout, 15000);
    }

    private void select(Row row) {
        if (row.requiresRestore() && !mayLaunch.getAsBoolean()) return;
        if (row.app().optJSONArray("windows").length() > 0) {
            choose(row.app(), row.window());
            return;
        }
        if (!mayLaunch.getAsBoolean()) return;
        launchPrompt = MobileUi.alert(context).setTitle(R.string.remote_apps_confirm)
                .setMessage(row.app().optString("name"))
                .setNegativeButton(android.R.string.cancel, null)
                .setPositiveButton(R.string.remote_apps_launch, (d, which) -> {
                    if (mayLaunch.getAsBoolean() && rows.contains(row)) choose(row.app(), null);
                }).create();
        launchPrompt.setOnDismissListener(d -> launchPrompt = null);
        launchPrompt.show();
    }

    private void choose(JSONObject app, JSONObject window) {
        if (busy() || dialog == null || (applicationOnly && app == null)) return;
        pending = UUID.randomUUID().toString();
        if (!request(app == null ? "desktop" : "select", pending, app, window)) {
            pending = null;
            showStatus(R.string.remote_apps_failed);
            return;
        }
        updateBusy();
        onTransition.run();
    }

    private void updateBusy() {
        if (dialog == null) return;
        dialog.setCancelable(needsSelection() || pending == null);
        refresh.setEnabled(!busy());
        desktop.setEnabled(!busy());
        list.setEnabled(!busy());
        close.setEnabled(needsSelection() || pending == null);
        if (busy()) showStatus(R.string.remote_apps_switching);
    }

    void receive(JSONObject event) {
        if ("remoteApplicationReady".equals(event.optString("event"))) {
            waiting = false;
            updateBusy();
            render();
            onTransition.run();
            return;
        }
        JSONObject response = event.optJSONObject("response");
        if (response == null) return;
        String id = response.isNull("id") ? null : response.optString("id");
        boolean matches = id != null && id.equals(listId) && dialog != null;
        switch (response.optString("operation")) {
            case "catalog" -> {
                if (!matches) return;
                handler.removeCallbacks(listTimeout);
                catalog = response.optJSONArray("applications");
                refresh.setEnabled(!busy());
                render();
            }
            case "thumbnail" -> {
                if (matches && !busy()) preview(response);
            }
            case "failure" -> {
                if (id != null && id.equals(pending)) {
                    pending = null;
                    updateBusy();
                    onTransition.run();
                } else if (matches) {
                    discardCatalog(false);
                    refresh.setEnabled(true);
                } else return;
                String message = response.optString("error", text(R.string.remote_apps_failed));
                if (message.contains(MobileStrings.legacyChinese(R.string.session_legacy_share_marker))) message = text(R.string.remote_apps_enable);
                if (dialog == null) Toast.makeText(context, message, Toast.LENGTH_LONG).show();
                else {
                    status.setText(message);
                    status.setVisibility(View.VISIBLE);
                }
            }
            case "state" -> {
                if (id != null && !id.equals(pending)) return;
                if (id == null && selection == null) return;
                selection = response.optJSONObject("selection");
                waiting = event.optBoolean("waiting");
                if (id != null) {
                    pending = null;
                    discardCatalog(false);
                    hide();
                }
                updateBusy();
                onTransition.run();
            }
        }
    }

    private void preview(JSONObject response) {
        String window = response.optString("windowID");
        String encoded = response.optString("jpeg");
        if (encoded.isEmpty() || encoded.length() > 32768 || previews.containsKey(window)) return;
        try {
            byte[] data = Base64.decode(encoded, Base64.NO_WRAP);
            BitmapFactory.Options options = new BitmapFactory.Options();
            options.inJustDecodeBounds = true;
            BitmapFactory.decodeByteArray(data, 0, data.length, options);
            if (!"image/jpeg".equals(options.outMimeType) || options.outWidth < 1 || options.outHeight < 1
                    || options.outWidth > 320 || options.outHeight > 320) return;
            Bitmap bitmap = BitmapFactory.decodeByteArray(data, 0, data.length);
            if (bitmap == null) return;
            previews.put(window, bitmap);
            for (int i = 0; i < list.getChildCount(); i++) {
                View child = list.getChildAt(i);
                if (child.getTag() instanceof Holder holder && window.equals(holder.image.getTag())) {
                    holder.image.clearColorFilter();
                    holder.image.setImageBitmap(bitmap);
                }
            }
        } catch (IllegalArgumentException ignored) { }
    }

    private void render() {
        if (dialog == null || catalog == null) return;
        String needle = search.getText().toString().trim().toLowerCase(Locale.ROOT);
        rows.clear();
        for (int i = 0; i < catalog.length(); i++) {
            JSONObject app = catalog.optJSONObject(i);
            if (app == null || (filter == 2 && !favorites.contains(app.optString("key")))) continue;
            JSONArray windows = app.optJSONArray("windows");
            if (windows == null) continue;
            boolean nameMatch = app.optString("name").toLowerCase(Locale.ROOT).contains(needle);
            boolean match = nameMatch;
            for (int j = 0; j < windows.length(); j++) {
                JSONObject window = windows.optJSONObject(j);
                if (window == null || (!nameMatch && !window.optString("title").toLowerCase(Locale.ROOT).contains(needle))) continue;
                match = true;
                if (filter == 1) rows.add(new Row(app, window));
            }
            if (filter != 1 && match) rows.add(new Row(app, null));
        }
        adapter.notifyDataSetChanged();
        showStatus(busy() ? R.string.remote_apps_switching : !rows.isEmpty() ? 0 :
                !needle.isEmpty() ? R.string.remote_apps_not_found :
                filter == 2 ? R.string.remote_apps_star_hint : R.string.remote_apps_empty);
    }

    private void favorite(String key) {
        if (!favorites.remove(key)) {
            if (favorites.size() >= 256) favorites.remove(favorites.iterator().next());
            favorites.add(key);
        }
        if (favoriteKey != null) preferences().edit().putStringSet(favoriteKey, new HashSet<>(favorites)).apply();
        render();
    }

    private final class Holder {
        final ImageView image = new ImageView(context);
        final TextView name = SessionWidgets.text(context, "", 16, SessionPalette.LABEL, true);
        final TextView detail = SessionWidgets.text(context, "", 13, SessionPalette.SEGMENT_IDLE, false);
        final TextView star = action(R.string.remote_apps_favorites, () -> {});
        final LinearLayout line = new LinearLayout(context);

        Holder() {
            line.setTag(this);
            line.setGravity(Gravity.CENTER_VERTICAL);
            line.setPadding(0, dp(9), 0, dp(9));
            image.setScaleType(ImageView.ScaleType.FIT_CENTER);
            image.setClipToOutline(true);
            image.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
            image.setBackground(SessionWidgets.shape(context, SessionPalette.SEGMENT_TRACK, 7));
            line.addView(image, new LinearLayout.LayoutParams(dp(76), dp(52)));
            LinearLayout labels = SessionWidgets.column(context);
            labels.setPadding(dp(12), 0, dp(6), 0);
            name.setSingleLine();
            name.setEllipsize(TextUtils.TruncateAt.MIDDLE);
            detail.setSingleLine();
            detail.setEllipsize(TextUtils.TruncateAt.END);
            labels.addView(name);
            labels.addView(detail);
            line.addView(labels, new LinearLayout.LayoutParams(0, -2, 1));
            star.setTextSize(23);
            star.setPadding(0, 0, 0, 0);
            star.setFocusable(false);
            line.addView(star, new LinearLayout.LayoutParams(dp(44), dp(48)));
        }
    }

    private final class Adapter extends BaseAdapter {
        @Override public int getCount() { return rows.size(); }
        @Override public Row getItem(int position) { return rows.get(position); }
        @Override public long getItemId(int position) { return position; }
        @Override public boolean areAllItemsEnabled() { return false; }
        @Override public boolean isEnabled(int position) {
            Row row = getItem(position);
            return !busy() && (mayLaunch.getAsBoolean() || (!row.requiresRestore() && row.app().optJSONArray("windows").length() > 0));
        }
        @Override public View getView(int position, View reusable, ViewGroup parent) {
            Holder h = reusable == null ? new Holder() : (Holder) reusable.getTag();
            Row row = getItem(position);
            JSONObject app = row.app(), window = row.window();
            JSONArray windows = app.optJSONArray("windows");
            JSONObject sample = window == null ? windows.optJSONObject(0) : window;
            String imageId = sample == null ? "" : sample.optString("id");
            h.image.setTag(imageId);
            Bitmap image = previews.get(imageId);
            if (image == null) {
                h.image.setImageResource(R.drawable.qd_session_window);
                h.image.setColorFilter(SessionPalette.SEGMENT_IDLE);
            } else {
                h.image.clearColorFilter();
                h.image.setImageBitmap(image);
            }
            h.name.setText(window == null ? app.optString("name") : window.optString("title"));
            if (row.requiresRestore()) {
                String action = text(mayLaunch.getAsBoolean() ? R.string.remote_apps_restore : R.string.remote_apps_no_restore);
                h.detail.setText(window == null ? action : action + " · " + app.optString("name"));
            } else {
                h.detail.setText(window != null ? app.optString("name") : windows.length() > 0
                        ? context.getString(R.string.remote_apps_count, windows.length())
                        : text(mayLaunch.getAsBoolean() ? R.string.remote_apps_launch : R.string.remote_apps_no_launch));
            }
            h.star.setVisibility(window != null ? View.GONE : View.VISIBLE);
            String key = app.optString("key");
            boolean selected = favorites.contains(key);
            h.star.setText(selected ? "★" : "☆");
            h.star.setTextColor(selected ? 0xffffb644 : SessionPalette.SEGMENT_IDLE);
            h.star.setContentDescription(text(selected ? R.string.remote_apps_remove : R.string.remote_apps_star));
            h.star.setOnClickListener(v -> { if (!busy()) favorite(key); });
            h.line.setAlpha(isEnabled(position) ? 1f : 0.6f);
            return h.line;
        }
    }
}
