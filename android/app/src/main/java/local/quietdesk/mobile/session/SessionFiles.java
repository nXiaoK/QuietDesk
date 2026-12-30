package local.quietdesk.mobile.session;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.BroadcastReceiver;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.provider.DocumentsContract;
import android.text.InputType;
import android.widget.EditText;
import android.widget.Toast;
import java.io.File;
import java.io.FileOutputStream;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.R;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/** File offers, clipboard, picker requests and screenshot export. */
final class SessionFiles {
    private final SessionActivity host;
    private final SessionState peer;
    final SessionTransferGuard transfers;
    private SessionTransferGuard.Route picking;
    private volatile long staging;
    private SessionUploads active;
    private AlertDialog incoming;
    private static final int REQ_PICK_SEND_FILES = 401;
    private static final int REQ_PICK_SAVE_FILES = 402;
    private static final int REQ_PICK_SCREENSHOT = 403;
    ArrayList<String> receivedFiles;
    ArrayList<String> exportingFiles;
    boolean savingReceivedFiles;
    boolean showFilesAfterConnect;
    String remoteClipboardKind = "";
    final RemoteScreenshot screenshot;
    final BroadcastReceiver screenshotScreenOff = new BroadcastReceiver() {
        @Override public void onReceive(Context context, Intent intent) {
            screenshot.foreground(false);
            screenshot.invalidate();
        }
    };
    boolean resumed;

    SessionFiles(SessionActivity host) {
        this.host = host;
        this.peer = host.peer;
        transfers = new SessionTransferGuard(host);
        screenshot = new RemoteScreenshot(host, host.uiHandler, REQ_PICK_SCREENSHOT,
            () -> host.panel.refreshOperationsPage(true));
    }

    void addExportPath(String path) {
        if (receivedFiles == null) receivedFiles = new ArrayList<>();
        if (!receivedFiles.contains(path)) receivedFiles.add(path);
    }

    void openRequestedFiles() {
        if (!showFilesAfterConnect || !resumed || !host.hasWindowFocus() || !peer.connected || !peer.pictureReady || host.isFinishing()) return;
        showFilesAfterConnect = false;
        if (peer.supportsClipboardSync) showClipboardAndFilesDialog();
        else Toast.makeText(host, R.string.device_unsupported, Toast.LENGTH_LONG).show();
    }

    void showClipboardAndFilesDialog() {
        String[] items = new String[] {
            host.getString(R.string.session_clipboard_push),
            host.getString(R.string.session_clipboard_enter),
            remoteClipboardKind.isEmpty() ? host.getString(R.string.session_clipboard_pull)
                    : host.getString(R.string.session_clipboard_pull_kind, remoteClipboardKind),
            host.getString(R.string.session_clipboard_files)
        };
        MobileUi.alert(host)
                .setTitle(R.string.session_clipboard_title)
                .setItems(items, (d, which) -> {
                    switch (which) {
                        case 0:
                            pushSystemClipboardToRemote();
                            break;
                        case 1:
                            showManualClipboardTextDialog();
                            break;
                        case 2:
                            host.engine.sendCommandJson("{\"op\":\"pullRemoteClipboard\"}");
                            break;
                        case 3:
                            launchSendFilesPicker();
                            break;
                        default:
                            break;
                    }
                })
                .setNegativeButton(R.string.session_close, null)
                .show();
    }

    private void pushSystemClipboardToRemote() {
        ClipboardManager cm = (ClipboardManager) host.getSystemService(Context.CLIPBOARD_SERVICE);
        if (cm == null || !cm.hasPrimaryClip() || cm.getPrimaryClip() == null
                || cm.getPrimaryClip().getItemCount() == 0) {
            Toast.makeText(host, R.string.session_clipboard_unreadable, Toast.LENGTH_SHORT).show();
            return;
        }
        CharSequence text = cm.getPrimaryClip().getItemAt(0).coerceToText(host);
        if (text == null || text.length() == 0) {
            Toast.makeText(host, R.string.session_clipboard_empty, Toast.LENGTH_SHORT).show();
            return;
        }
        try {
            JSONObject cmd = new JSONObject();
            cmd.put("op", "pushClipboardText");
            cmd.put("text", text.toString());
            host.engine.sendCommandJson(cmd.toString());
            Toast.makeText(host, R.string.session_clipboard_sent, Toast.LENGTH_SHORT).show();
        } catch (Exception ignored) {
        }
    }

    private void showManualClipboardTextDialog() {
        MobileUi ui = new MobileUi(host);
        EditText input = ui.input(host.getString(R.string.session_clipboard_hint), "",
                InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_MULTI_LINE);
        ui.alert()
                .setTitle(R.string.session_clipboard_send)
                .setView(input)
                .setPositiveButton(R.string.session_send, (d, w) -> {
                    String val = input.getText().toString();
                    if (!val.isEmpty()) {
                        try {
                            JSONObject cmd = new JSONObject();
                            cmd.put("op", "pushClipboardText");
                            cmd.put("text", val);
                            host.engine.sendCommandJson(cmd.toString());
                        } catch (Exception ignored) {
                        }
                    }
                })
                .setNegativeButton(host.getString(R.string.cancel), null)
                .show();
    }

    void resetTransfers() {
        picking = null;
        staging++;
        if (incoming != null) incoming.dismiss();
        incoming = null;
        transfers.reset();
        if (active != null) active.discard();
        active = null;
    }

    void pauseConfirmations() {
        if (incoming != null) incoming.cancel();
        transfers.cancel();
    }

    void permissionChanged() {
        if (peer.allows("filesToHost") && peer.allows("filesToViewer") && peer.sessionPermissions != null) return;
        if (!peer.allows("filesToHost") || peer.sessionPermissions == null) {
            picking = null;
            staging++;
        }
        if (incoming != null && (!peer.allows("filesToViewer") || peer.sessionPermissions == null)) incoming.cancel();
        transfers.cancel();
    }

    private void launchSendFilesPicker() {
        picking = transfers.current();
        if (picking == null || !peer.allows("filesToHost")) {
            Toast.makeText(host, R.string.op_transfer_retry, Toast.LENGTH_LONG).show();
            return;
        }
        Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT);
        intent.addCategory(Intent.CATEGORY_OPENABLE);
        intent.setType("*/*");
        intent.putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true);
        try { host.startActivityForResult(intent, REQ_PICK_SEND_FILES); }
        catch (android.content.ActivityNotFoundException failed) {
            picking = null;
            Toast.makeText(host, R.string.op_transfer_stage, Toast.LENGTH_LONG).show();
        }
    }

    void chooseReceivedFilesDirectory() {
        if (receivedFiles == null || exportingFiles != null || savingReceivedFiles) return;
        exportingFiles = new ArrayList<>(receivedFiles);
        try {
            host.startActivityForResult(new Intent(Intent.ACTION_OPEN_DOCUMENT_TREE), REQ_PICK_SAVE_FILES);
        } catch (android.content.ActivityNotFoundException error) {
            exportingFiles = null;
            Toast.makeText(host, R.string.session_files_picker_unavailable, Toast.LENGTH_SHORT).show();
        }
    }

    private void saveReceivedFiles(Uri directory) {
        ArrayList<String> batch = exportingFiles;
        exportingFiles = null;
        if (batch == null || directory == null || !DocumentsContract.isTreeUri(directory)) {
            host.panel.refreshOperationsPage(true);
            return;
        }
        savingReceivedFiles = true;
        host.panel.refreshOperationsPage(true);
        new Thread(() -> {
            ArrayList<String> remaining = ReceivedFileExport.save(host.getContentResolver(), directory, batch);
            host.runOnUiThread(() -> {
                savingReceivedFiles = false;
                if (receivedFiles != null) {
                    batch.removeAll(remaining);
                    receivedFiles.removeAll(batch);
                    if (receivedFiles.isEmpty()) receivedFiles = null;
                }
                if (!host.isDestroyed()) {
                    host.panel.refreshOperationsPage(true);
                    int saved = batch.size();
                    String message = remaining.isEmpty() ? host.getString(R.string.session_files_saved, saved)
                            : host.getString(R.string.session_files_saved_partial, saved, remaining.size());
                    Toast.makeText(host, message, Toast.LENGTH_LONG).show();
                }
            });
        }, "quietdesk-file-export").start();
    }

    void result(int requestCode, int resultCode, Intent data) {
        if (requestCode == REQ_PICK_SCREENSHOT) {
            screenshot.pickerResult(host.engine.sessionHandle, resultCode, data);
            return;
        }
        if (requestCode == REQ_PICK_SAVE_FILES) {
            saveReceivedFiles(resultCode == Activity.RESULT_OK && data != null ? data.getData() : null);
            return;
        }
        if (requestCode != REQ_PICK_SEND_FILES) return;
        var binding = picking;
        picking = null;
        if (binding == null || binding != transfers.current() || !peer.allows("filesToHost")
                || resultCode != Activity.RESULT_OK || data == null || host.engine.sessionHandle == 0) {
            return;
        }
        final List<Uri> uris = new ArrayList<>();
        if (data.getClipData() != null) {
            ClipData clip = data.getClipData();
            for (int i = 0; i < clip.getItemCount(); i++) {
                Uri u = clip.getItemAt(i).getUri();
                if (u != null) uris.add(u);
            }
        } else if (data.getData() != null) {
            uris.add(data.getData());
        }
        if (uris.isEmpty()) {
            return;
        }
        long job = ++staging;
        new Thread(() -> {
            try {
                SessionUploads batch = SessionUploads.read(host.getContentResolver(), host.getCacheDir(), uris, () -> job == staging);
                host.runOnUiThread(() -> {
                    if (job != staging || binding != transfers.current() || !peer.allows("filesToHost")) {
                        batch.discard();
                        return;
                    }
                    transfers.confirm(binding, batch.bytes(), approved -> {
                        if (approved && job == staging && binding == transfers.current() && peer.allows("filesToHost")) {
                            try {
                                JSONObject cmd = new JSONObject().put("op", "sendFiles").put("paths", batch.paths())
                                        .put("scope", binding.scope());
                                if (host.engine.sendCommandJson(cmd.toString())) {
                                    if (active != null) active.discard();
                                    active = batch;
                                    Toast.makeText(host, host.getString(R.string.op_transfer_ready, batch.paths().length()),
                                            Toast.LENGTH_SHORT).show();
                                    return;
                                }
                            } catch (JSONException invalid) { }
                            Toast.makeText(host, R.string.op_transfer_retry, Toast.LENGTH_LONG).show();
                        }
                        batch.discard();
                    });
                });
            } catch (java.io.IOException | RuntimeException failure) {
                host.runOnUiThread(() -> {
                    if (job == staging && !host.isDestroyed()) Toast.makeText(host, R.string.op_transfer_stage, Toast.LENGTH_LONG).show();
                });
            }
        }, "quietdesk-file-stage").start();
    }

    private void reply(SessionTransferGuard.Route binding, String offer, boolean accept) {
        if (binding == null || binding != transfers.current()) return;
        try {
            var cmd = new JSONObject().put("op", "respondFileOffer").put("scope", binding.scope()).put("offer", offer)
                    .put("accept", accept && peer.allows("filesToViewer"));
            boolean sent = host.engine.sendCommandJson(cmd.toString());
            if (accept && !sent) Toast.makeText(host, R.string.op_transfer_retry, Toast.LENGTH_LONG).show();
        } catch (JSONException ignored) { }
    }

    void showIncomingFileOfferDialog(JSONObject ev) {
        var binding = transfers.current();
        String offer = ev.optString("offer");
        if (binding == null || !binding.scope().equals(ev.optString("scope")) || !SessionTransferGuard.identifier(offer)) return;
        long bytes = ev.optLong("bytes", -1);
        int entries = ev.optInt("entries", 0);
        if (!peer.allows("filesToViewer") || bytes < 0 || entries < 1 || entries > 200000 || !resumed) {
            reply(binding, offer, false);
            return;
        }
        if (incoming != null) incoming.dismiss();
        transfers.cancel();
        StringBuilder text = new StringBuilder(host.getString(R.string.op_transfer_request, entries, formatBytes(bytes)));
        JSONArray names = ev.optJSONArray("names");
        if (names != null) {
            for (int i = 0; i < Math.min(6, names.length()); i++) {
                String name = names.optString(i, host.getString(R.string.op_transfer_one))
                        .replaceAll("[\\p{Cc}\\u2028-\\u202e\\u2066-\\u2069]", " ");
                text.append("\n• ").append(name, 0, Math.min(name.length(), 160));
            }
            if (names.length() > 6) text.append("\n… ").append(host.getString(R.string.op_transfer_more, names.length()));
        }
        AlertDialog prompt = MobileUi.alert(host)
                .setTitle(R.string.op_transfer_incoming)
                .setMessage(text)
                .setPositiveButton(R.string.op_transfer_accept, (d, w) -> {
                    if (d != incoming) return;
                    d.dismiss();
                    incoming = null;
                    transfers.confirm(binding, bytes, approved -> reply(binding, offer, approved));
                })
                .setNegativeButton(R.string.deny, (d, w) -> reply(binding, offer, false))
                .setOnCancelListener(d -> reply(binding, offer, false))
                .create();
        incoming = prompt;
        prompt.setOnDismissListener(d -> { if (incoming == d) incoming = null; });
        prompt.show();
    }

    File receivedDownloadsDir() {
        File ext = host.getExternalFilesDir(null);
        File dir = new File(ext != null ? ext : host.getFilesDir(), "ReceivedFiles");
        if (!dir.exists()) {
            dir.mkdirs();
        }
        return dir;
    }

    private static String formatBytes(long bytes) {
        if (bytes < 1024) return bytes + " B";
        if (bytes < 1024 * 1024) return String.format(Locale.US, "%.1f KB", bytes / 1024.0);
        return String.format(Locale.US, "%.2f MB", bytes / (1024.0 * 1024.0));
    }

    void onClipboardManifest(JSONObject ev) {
        remoteClipboardKind = ev.optString("kind", "");
    }

    void onClipboardText(JSONObject ev) {
        String text = ev.optString("text", "");
        ClipboardManager cm = (ClipboardManager) host.getSystemService(Context.CLIPBOARD_SERVICE);
        if (cm != null && !text.isEmpty()) {
            cm.setPrimaryClip(ClipData.newPlainText("QuietDesk", text));
            Toast.makeText(host, host.getString(R.string.session_clipboard_pulled, text.length()), Toast.LENGTH_SHORT).show();
        }
    }

    void onClipboardPng(JSONObject ev) {
        byte[] png = host.engine.clipboardImage();
        if (png != null && png.length > 0) {
            File outDir = receivedDownloadsDir();
            File outFile = new File(outDir, "clipboard-" + System.currentTimeMillis() + ".png");
            try (FileOutputStream fos = new FileOutputStream(outFile)) {
                fos.write(png);
                Toast.makeText(host, host.getString(R.string.session_clipboard_image, outFile.getName()), Toast.LENGTH_SHORT).show();
            } catch (Exception ignored) {
            }
        }
    }

    void onFilesReceived(JSONObject ev) throws JSONException {
        boolean ok = ev.optBoolean("success", false);
        JSONArray paths = ev.optJSONArray("paths");
        if (paths != null && paths.length() > 0) {
            for (int path = 0; path < paths.length(); path++) {
                addExportPath(paths.getString(path));
            }
            host.panel.refreshOperationsPage(true);
        }
        Toast.makeText(host, ok ? R.string.session_files_received : R.string.session_files_receive_failed,
                Toast.LENGTH_LONG).show();
    }
}
