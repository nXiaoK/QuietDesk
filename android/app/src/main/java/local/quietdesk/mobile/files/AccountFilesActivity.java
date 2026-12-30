package local.quietdesk.mobile.files;

import android.animation.ValueAnimator;
import android.app.Activity;
import android.content.Context;
import local.quietdesk.mobile.AppLanguage;
import android.os.Build;
import android.view.Gravity;
import local.quietdesk.mobile.account.AccountManager;
import local.quietdesk.mobile.account.DeviceRoute;
import local.quietdesk.mobile.R;
import android.content.ContentResolver;
import android.content.Intent;
import android.database.Cursor;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.provider.OpenableColumns;
import android.text.format.Formatter;
import android.view.View;
import android.view.ViewGroup;
import android.widget.BaseAdapter;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ListView;
import android.widget.TextView;
import android.widget.Toast;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.TrafficConfirmation;
import local.quietdesk.mobile.core.NativeBridge;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

public final class AccountFilesActivity extends Activity {
    public static void open(Activity activity, DeviceRoute route, String name) {
        activity.startActivity(route.put(new Intent(activity, AccountFilesActivity.class))
                .putExtra(EXTRA_PEER, route.uuid()).putExtra(EXTRA_NAME, name));
        activity.overridePendingTransition(R.anim.qd_sheet_in, R.anim.qd_route_hold);
    }

    private static final String EXTRA_PEER = "local.quietdesk.mobile.files.PEER";
    private static final String EXTRA_NAME = "local.quietdesk.mobile.files.NAME";
    private static final int OPEN = 6101;
    private static final int SAVE = 6102;

    private record Entry(String name, String path, String kind, long bytes) {}
    private record Download(File file, String name) {}

    private final Handler screen = new Handler(Looper.getMainLooper());
    private final ExecutorService storage = Executors.newSingleThreadExecutor();
    private final List<Entry> entries = new ArrayList<>();
    private volatile long handle;
    private long revision;
    private boolean ready;
    private boolean busy;
    private boolean saving;
    private String peer;
    private String path = "";
    private String parent;
    private File staging;
    private File upload;
    private Download download;
    private MobileUi ui;
    private TextView status;
    private Button up;
    private Button send, receive, media, here, clear;
    private TextView banner, location;
    private LinearLayout directory;
    private ListView list;
    private Boolean pendingMedia;
    private ValueAnimator animation;
    private DeviceRoute route;
    private final TransferHistory history = new TransferHistory();
    private TransferPanel panel;
    private volatile long task;
    private long pickerHandle;
    private boolean cancelling;
    private final AccountManager.Listener changes = (state, error) -> {
        if (route.resolve(state) == null) unavailable();
    };
    private Button retry;
    private EntryList items;

    private final Runnable poll = new Runnable() {
        @Override public void run() {
            if (handle == 0) return;
            JSONObject reply = command("state", "handle", handle, "since", revision);
            if (!reply.optBoolean("ok")) {
                fail(reply.optString("error", getString(R.string.files_closed)));
                return;
            }
            revision = reply.optLong("revision");
            if (!reply.isNull("committedBytes") && upload != null) {
                history.sent(task, reply.optLong("committedBytes", -1));
                task = 0;
                panel.refresh();
                status.setText(getString(R.string.files_received_by_peer));
            }
            JSONObject update = reply.optJSONObject("update");
            if (update != null) render(update);
            if (handle != 0) screen.postDelayed(this, 150);
        }
    };

    @Override protected void attachBaseContext(Context base) {
        super.attachBaseContext(AppLanguage.wrap(base));
    }

    @Override protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        peer = getIntent().getStringExtra(EXTRA_PEER);
        try {
            staging = Files.createTempDirectory(getCacheDir().toPath(), "account-files-").toFile();
        } catch (IOException error) {
            Toast.makeText(this, getString(R.string.files_staging_failed), Toast.LENGTH_SHORT).show();
            finish();
            return;
        }
        ui = new MobileUi(this);
        LinearLayout content = ui.vertical();
        content.setBackgroundColor(ui.page);
        LinearLayout bar = ui.horizontal();
        View done = ui.iconButton(MobileUi.Icon.BACK, getString(R.string.files_close));
        done.setOnClickListener(view -> finish());
        bar.addView(done, new LinearLayout.LayoutParams(ui.dp(50), ui.dp(52)));
        TextView title = ui.text(getIntent().getStringExtra(EXTRA_NAME), 19, ui.text, true);
        title.setMaxLines(2);
        title.setAccessibilityHeading(true);
        bar.addView(title, new LinearLayout.LayoutParams(0, -2, 1));
        content.addView(bar);
        banner = ui.text("", 14, ui.success, true);
        banner.setGravity(Gravity.CENTER);
        banner.setBackgroundColor(ui.tint);
        banner.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        content.addView(banner, new LinearLayout.LayoutParams(-1, ui.dp(40)));
        list = new ListView(this);
        int inset = ui.dp(16);
        list.setPadding(inset, 0, inset, inset);
        list.setClipToPadding(false);
        LinearLayout top = ui.vertical();
        LinearLayout tools = ui.horizontal();
        tools.setGravity(Gravity.FILL);
        tools.setPadding(0, ui.dp(12), 0, ui.dp(8));
        media = tool(tools, getString(R.string.files_media), android.R.drawable.ic_menu_gallery, ui.success, () -> select(true));
        send = tool(tools, getString(R.string.files_send), android.R.drawable.ic_menu_upload, ui.dark ? 0xFFFFBF73 : 0xFFA4590C, () -> select(false));
        receive = tool(tools, getString(R.string.files_download), android.R.drawable.stat_sys_download, ui.brand, () -> {
            pendingMedia = null;
            status.setText(getString(R.string.files_choose_download));
            directoryFirst(true);
            updateButtons();
        });
        top.addView(tools);
        status = ui.text("", 14, ui.muted, false);
        status.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        status.setPadding(0, ui.dp(4), 0, ui.dp(8));
        top.addView(status);
        retry = ui.button(getString(R.string.files_reconnect), false);
        retry.setOnClickListener(view -> connect());
        top.addView(retry);
        panel = new TransferPanel(this, ui, history, this::cancelTransfer);
        top.addView(panel);
        directory = ui.vertical();
        location = ui.text(getString(R.string.files_shared_directory), 15, ui.text, true);
        location.setPadding(0, ui.dp(14), 0, ui.dp(8));
        directory.addView(location);
        LinearLayout navigation = ui.horizontal();
        up = ui.button(getString(R.string.files_up), false);
        up.setOnClickListener(view -> sendOperation("list", "path", parent));
        navigation.addView(up);
        here = ui.button(getString(R.string.files_send_here), true);
        here.setOnClickListener(v -> { if (pendingMedia != null) select(pendingMedia); });
        navigation.addView(here, new LinearLayout.LayoutParams(0, -2, 1));
        clear = ui.button(getString(R.string.cancel), false);
        clear.setOnClickListener(v -> {
            pendingMedia = null;
            directoryFirst(false);
            status.setText("");
            updateButtons();
        });
        navigation.addView(clear);
        directory.addView(navigation);
        top.addView(directory);
        list.addHeaderView(top, null, false);
        items = new EntryList();
        list.setAdapter(items);
        list.setOnItemClickListener((view, item, position, id) -> {
            int index = position - list.getHeaderViewsCount();
            if (!ready || busy || index < 0 || index >= entries.size()) return;
            Entry entry = entries.get(index);
            if ("file".equals(entry.kind())) {
                if (pendingMedia == null) beginDownload(entry);
            } else {
                sendOperation("list", "path", entry.path());
            }
        });
        content.addView(list, new LinearLayout.LayoutParams(-1, 0, 1));
        setContentView(content);
        ui.applySystemInsets(content, getWindow(), ui.page, ui.page);
        route = DeviceRoute.read(getIntent());
        if (!route.uuid().equals(peer) || !DeviceRoute.available(route.resolve(AccountManager.get(this).state()))) {
            unavailable();
            return;
        }
        AccountManager.get(this).addListener(changes);
        connect();
    }

    private void unavailable() {
        if (!isFinishing()) {
            Toast.makeText(this, getString(R.string.files_device_changed), Toast.LENGTH_SHORT).show();
            reset();
            finish();
        }
    }

    private void directoryFirst(boolean value) {
        panel.setVisibility(value ? View.GONE : View.VISIBLE);
        list.setSelection(0);
    }

    private Button tool(LinearLayout row, String name, int icon, int tint, Runnable action) {
        Button button = ui.button(name, false);
        android.graphics.drawable.Drawable glyph = getDrawable(icon).mutate();
        glyph.setTint(tint);
        glyph.setBounds(0, 0, ui.dp(29), ui.dp(29));
        button.setCompoundDrawables(null, glyph, null, null);
        button.setCompoundDrawablePadding(ui.dp(6));
        button.setPadding(ui.dp(2), ui.dp(12), ui.dp(2), ui.dp(12));
        button.setTextSize(13);
        button.setOnClickListener(v -> action.run());
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(0, -1, 1);
        if (row.getChildCount() > 0) params.setMarginStart(ui.dp(6));
        row.addView(button, params);
        return button;
    }

    private void select(boolean photos) {
        if (busy || !ready) return;
        if (path.isEmpty()) {
            pendingMedia = photos;
            status.setText(getString(R.string.files_choose_destination));
            directoryFirst(true);
            updateButtons();
            return;
        }
        pendingMedia = null;
        directoryFirst(false);
        status.setText("");
        Intent picker = new Intent(Intent.ACTION_OPEN_DOCUMENT)
                .addCategory(Intent.CATEGORY_OPENABLE).setType("*/*");
        if (photos) {
            picker.putExtra(Intent.EXTRA_MIME_TYPES, new String[] {"image/*", "video/*"});
            if (Build.VERSION.SDK_INT >= 33) {
                Intent mediaPicker = new Intent(android.provider.MediaStore.ACTION_PICK_IMAGES);
                if (mediaPicker.resolveActivity(getPackageManager()) != null) picker = mediaPicker;
            }
        }
        choose(picker, OPEN);
    }

    private final Runnable collapse = () -> {
        if (!ready) return;
        int height = banner.getHeight();
        animation = ValueAnimator.ofFloat(1, 0).setDuration(160);
        animation.addUpdateListener(value -> {
            float ratio = (float) value.getAnimatedValue();
            banner.setAlpha(ratio);
            banner.getLayoutParams().height = Math.round(height * ratio);
            banner.requestLayout();
            if (ratio == 0) banner.setVisibility(View.GONE);
        });
        animation.start();
    };

    private void banner(String message) {
        screen.removeCallbacks(collapse);
        if (animation != null) animation.cancel();
        animation = null;
        banner.setVisibility(message == null ? View.GONE : View.VISIBLE);
        banner.setAlpha(1);
        banner.getLayoutParams().height = ui.dp(40);
        banner.setText(message);
        banner.requestLayout();
    }

    private void connect() {
        if (!DeviceRoute.available(route.resolve(AccountManager.get(this).state()))) {
            unavailable();
            return;
        }
        reset();
        banner(getString(R.string.files_connecting));
        status.setText("");
        revision = 0;
        JSONObject opened = command("open", "peer", peer);
        handle = opened.optLong("handle");
        if (handle == 0) {
            fail(opened.optString("error", getString(R.string.files_connect_failed)));
            return;
        }
        updateButtons();
        screen.post(poll);
    }

    private void render(JSONObject update) {
        switch (update.optString("status")) {
            case "confirm" -> {
                long session = handle, version = revision;
                TrafficConfirmation.ask(this, update.optJSONObject("quote"), (accepted, second) -> {
                    if (session == 0 || session != handle || version != revision || isDestroyed()) return;
                    command("approve", "handle", session, "revision", version, "accepted", accepted, "second", second);
                });
            }
            case "listing" -> {
                if (!ready) {
                    banner(getString(R.string.files_connected));
                    screen.postDelayed(collapse, 1100);
                }
                if (upload != null) status.setText(getString(R.string.files_received_by_peer));
                releaseUpload();
                ready = true;
                busy = false;
                path = update.optString("path");
                parent = update.isNull("parent") ? null : update.optString("parent");
                replaceEntries(update.optJSONArray("entries"));
                String location = path.isEmpty() ? getString(R.string.files_shared_directory) : path;
                if (update.optBoolean("truncated")) location = getString(R.string.files_partial_listing, location);
                if (entries.isEmpty()) location = getString(R.string.files_empty_directory, location);
                this.location.setText(location);
            }
            case "uploadCommitted" -> status.setText(getString(R.string.files_upload_refreshing));
            case "uploading", "downloading" -> {
                history.progress(task, null, update.optLong("bytes"), update.optLong("total", -1),
                        upload != null ? getString(R.string.files_sending) : getString(R.string.files_receiving));
                panel.progress(cancelling, true);
            }
            case "cancelled" -> finishLocal(getString(R.string.files_transfer_cancelled));
            case "downloaded" -> {
                if (download == null) return;
                if (cancelling) {
                    finishLocal(getString(R.string.files_transfer_cancelled));
                    return;
                }
                long bytes = update.optLong("bytes");
                history.progress(task, null, bytes, bytes, getString(R.string.files_pending_save));
                panel.progress(false, false);
                Intent picker = new Intent(Intent.ACTION_CREATE_DOCUMENT)
                        .addCategory(Intent.CATEGORY_OPENABLE).setType("application/octet-stream")
                        .putExtra(Intent.EXTRA_TITLE, download.name());
                status.setText(getString(R.string.files_choose_save));
                choose(picker, SAVE);
            }
            case "failed" -> {
                fail(update.optString("error", getString(R.string.files_disconnected)));
                return;
            }
            default -> { }
        }
        updateButtons();
    }

    private void replaceEntries(JSONArray values) {
        entries.clear();
        if (values != null) for (int i = 0; i < values.length(); i++) {
            JSONObject value = values.optJSONObject(i);
            if (value == null) continue;
            String kind = value.optString("kind");
            entries.add(new Entry(value.optString("name"), value.optString("path"), kind, value.optLong("size")));
        }
        items.notifyDataSetChanged();
    }

    private void beginDownload(Entry entry) {
        try {
            File location = Files.createTempDirectory(staging.toPath(), "download-").toFile();
            download = new Download(new File(location, "transferred"), entry.name());
            beginTask(entry.name(), false, entry.bytes());
            sendOperation("download", "path", entry.path(), "destination", download.file().getAbsolutePath());
        } catch (IOException error) {
            status.setText(getString(R.string.files_download_failed));
            updateButtons();
        }
    }

    private void beginTask(String name, boolean sending, long total) {
        status.setText("");
        cancelling = false;
        task = history.begin(name, sending, total);
        directoryFirst(false);
        panel.refresh();
        panel.progress(false, true);
    }

    private void cancelTransfer() {
        if (history.active() == null || saving || cancelling) return;
        if (upload == null && download == null) {
            // Cancelling a document provider read never issues a remote request.
            finishLocal(getString(R.string.files_transfer_cancelled));
            return;
        }
        cancelling = true;
        panel.progress(true, true);
        if (!command("cancel", "handle", handle).optBoolean("ok")) fail(getString(R.string.files_cancel_unconfirmed));
    }

    private void sendOperation(String kind, Object... values) {
        JSONObject operation = object(values);
        try {
            operation.put("kind", kind);
        } catch (JSONException error) {
            fail(getString(R.string.files_operation_failed));
            return;
        }
        busy = true;
        updateButtons();
        if (!command("operate", "handle", handle, "operation", operation).optBoolean("ok")) {
            fail(getString(R.string.files_unavailable));
        }
    }

    private void choose(Intent picker, int request) {
        busy = true;
        pickerHandle = handle;
        updateButtons();
        try {
            startActivityForResult(picker, request);
        } catch (android.content.ActivityNotFoundException | SecurityException error) {
            finishLocal(getString(R.string.files_picker_unavailable));
        }
    }

    @Override protected void onActivityResult(int request, int result, Intent data) {
        super.onActivityResult(request, result, data);
        if ((request != OPEN && request != SAVE) || handle == 0 || pickerHandle != handle) return;
        pickerHandle = 0;
        Uri uri = result == RESULT_OK && data != null ? data.getData() : null;
        if (uri == null || !ContentResolver.SCHEME_CONTENT.equals(uri.getScheme())) {
            finishLocal(getString(R.string.files_cancelled));
            return;
        }
        long session = handle;
        if (request == OPEN) {
            beginTask(getString(R.string.files_selected), true, -1);
            long id = task;
            storage.execute(() -> stageUpload(uri, session, id));
        } else if (download != null) {
            File file = download.file();
            status.setText(getString(R.string.files_saving_now));
            updateButtons();
            saving = true;
            long id = task;
            history.progress(id, null, file.length(), file.length(), getString(R.string.files_saving));
            panel.progress(false, false);
            storage.execute(() -> saveDownload(uri, file, session, id));
        }
    }

    private void stageUpload(Uri uri, long session, long id) {
        File directory = null;
        try {
            String name = selectedName(uri);
            directory = Files.createTempDirectory(staging.toPath(), "upload-").toFile();
            File source = new File(directory, name);
            try (InputStream in = getContentResolver().openInputStream(uri);
                 OutputStream out = Files.newOutputStream(source.toPath())) {
                copy(in, out, session, id);
            }
            screen.post(() -> {
                if (handle != session || task != id) {
                    deleteOperationFiles(source);
                    return;
                }
                upload = source;
                history.progress(id, name, 0, source.length(), getString(R.string.files_sending));
                panel.progress(false, true);
                sendOperation("upload", "source", source.getAbsolutePath(), "directory", path);
            });
        } catch (Exception error) {
            cleanup(directory);
            screen.post(() -> { if (handle == session && task == id) finishLocal(getString(R.string.files_read_failed)); });
        }
    }

    private String selectedName(Uri uri) throws IOException {
        try (Cursor cursor = getContentResolver().query(uri, new String[]{OpenableColumns.DISPLAY_NAME}, null, null, null)) {
            if (cursor != null && cursor.moveToFirst()) {
                String name = cursor.getString(0);
                if (name != null && !name.isBlank() && !name.equals(".") && !name.equals("..")
                        && !name.contains("/") && !name.contains("\\")) return name;
            }
        }
        throw new IOException();
    }

    private void saveDownload(Uri uri, File file, long session, long id) {
        long bytes = file.length();
        try (InputStream in = Files.newInputStream(file.toPath());
             OutputStream out = getContentResolver().openOutputStream(uri, "w")) {
            copy(in, out, session, id);
        } catch (Exception error) {
            screen.post(() -> { if (handle == session && task == id) finishLocal(getString(R.string.files_save_incomplete)); });
            return;
        }
        screen.post(() -> {
            if (handle != session || task != id) return;
            history.saved(id, bytes);
            finishLocal(getString(R.string.files_save_complete));
        });
    }

    private void copy(InputStream in, OutputStream out, long session, long id) throws IOException {
        if (in == null || out == null) throw new IOException();
        byte[] chunk = new byte[64 * 1024];
        for (int length; (length = in.read(chunk)) != -1;) {
            if (handle != session || task != id) throw new IOException();
            out.write(chunk, 0, length);
        }
    }

    private void finishLocal(String message) {
        history.stop(task, message);
        task = 0;
        panel.refresh();
        cancelling = false;
        saving = false;
        releaseUpload();
        releaseDownload();
        busy = false;
        status.setText(message);
        updateButtons();
    }

    private void fail(String message) {
        boolean savingFile = saving;
        history.stop(task, message);
        reset();
        status.setText(savingFile ? getString(R.string.files_may_be_partial, message) : message);
        updateButtons();
    }

    private void reset() {
        screen.removeCallbacks(poll);
        banner(null);
        pendingMedia = null;
        history.stop(task, getString(R.string.files_closed));
        task = 0;
        pickerHandle = 0;
        panel.refresh();
        directoryFirst(false);
        cancelling = false;
        long previous = handle;
        handle = 0;
        if (previous != 0) command("close", "handle", previous);
        releaseUpload();
        releaseDownload();
        saving = false;
        ready = false;
        busy = false;
        entries.clear();
        items.notifyDataSetChanged();
    }

    private void updateButtons() {
        up.setEnabled(ready && !busy && parent != null);
        for (Button tool : new Button[]{send, receive, media}) {
            tool.setEnabled(ready && !busy);
            tool.setAlpha(tool.isEnabled() ? 1 : 0.5f);
        }
        status.setVisibility(status.length() == 0 ? View.GONE : View.VISIBLE);
        directory.setVisibility(ready ? View.VISIBLE : View.GONE);
        up.setAlpha(up.isEnabled() ? 1f : .45f);
        here.setVisibility(pendingMedia != null && !path.isEmpty() ? View.VISIBLE : View.GONE);
        here.setEnabled(ready && !busy);
        clear.setVisibility(panel.getVisibility() == View.GONE ? View.VISIBLE : View.GONE);
        clear.setText(pendingMedia == null ? getString(R.string.files_back_to_tasks) : getString(R.string.cancel));
        clear.setEnabled(ready && !busy);
        retry.setVisibility(handle == 0 && !ready ? View.VISIBLE : View.GONE);
    }

    private void releaseUpload() {
        if (upload != null) deleteOperationFiles(upload);
        upload = null;
    }

    private void releaseDownload() {
        if (download != null) deleteOperationFiles(download.file());
        download = null;
    }

    private static void deleteOperationFiles(File file) {
        cleanup(file.getParentFile());
    }

    private static void cleanup(File directory) {
        if (directory == null) return;
        File[] children = directory.listFiles();
        if (children != null) for (File child : children) child.delete();
        directory.delete();
    }

    private static JSONObject command(String op, Object... values) {
        try {
            JSONObject command = object(values).put("op", op);
            return new JSONObject(NativeBridge.accountFilesCommand(command.toString()));
        } catch (JSONException | LinkageError error) {
            return new JSONObject();
        }
    }

    private static JSONObject object(Object... values) {
        JSONObject object = new JSONObject();
        try {
            for (int i = 0; i < values.length; i += 2) object.put((String) values[i], values[i + 1]);
            return object;
        } catch (JSONException error) {
            throw new IllegalArgumentException(error);
        }
    }

    private String size(long bytes) {
        return Formatter.formatShortFileSize(this, bytes);
    }

    @Override protected void onDestroy() {
        if (staging != null) {
            AccountManager.get(this).removeListener(changes);
            reset();
            storage.execute(() -> cleanup(staging));
        }
        storage.shutdown();
        super.onDestroy();
    }

    private final class EntryList extends BaseAdapter {
        @Override public int getCount() { return entries.size(); }
        @Override public Entry getItem(int index) { return entries.get(index); }
        @Override public long getItemId(int index) { return index; }

        @Override public View getView(int index, View previous, ViewGroup container) {
            Entry entry = getItem(index);
            TextView row = previous instanceof TextView text ? text : ui.text("", 16, ui.text, false);
            int padding = ui.dp(12);
            row.setPadding(0, padding, 0, padding);
            boolean file = "file".equals(entry.kind());
            row.setText(file ? entry.name() + " · " + size(entry.bytes()) : entry.name() + " ›");
            row.setAlpha(file && pendingMedia != null ? 0.45f : 1);
            row.setContentDescription(getString(file
                    ? pendingMedia == null ? R.string.files_download_named : R.string.files_disabled_named
                    : R.string.files_open_named, entry.name()));
            return row;
        }
    }
}
