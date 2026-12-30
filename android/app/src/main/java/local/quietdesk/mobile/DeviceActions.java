package local.quietdesk.mobile;

import android.content.Intent;
import android.widget.Toast;

import local.quietdesk.mobile.MobileUi.Icon;
import local.quietdesk.mobile.account.AccountAddress;
import local.quietdesk.mobile.account.AccountManager;
import local.quietdesk.mobile.account.DeviceDetailsActivity;
import local.quietdesk.mobile.account.DeviceDirectory;
import local.quietdesk.mobile.account.DeviceRoute;
import local.quietdesk.mobile.files.AccountFilesActivity;
import local.quietdesk.mobile.net.LanDiscovery.DiscoveredHost;
import local.quietdesk.mobile.session.SessionActivity;
import local.quietdesk.mobile.storage.DeviceRecord;
import local.quietdesk.mobile.storage.DeviceRecordStore;
import org.json.JSONException;
import org.json.JSONObject;

/** Re-resolve a directory route at the time of each action. A login change
 * must never turn an old menu into a request against a different account. */
final class DeviceActions {
    record Entry(String title, String subtitle, DeviceRoute account, DeviceRecord saved, DiscoveredHost nearby) {
        String recordId() {
            if (saved == null) return null;
            if (account != null && AccountAddress.deviceId(saved.address) != account.nid()) return null;
            return saved.id;
        }
    }

    private final MainActivity host;
    private final DeviceDirectory directory;
    private final DeviceRecordStore store;
    private final AccountManager account;
    private final MobileUi ui;

    DeviceActions(MainActivity host, DeviceDirectory directory, DeviceRecordStore store, MobileUi ui) {
        this.host = host;
        this.directory = directory;
        this.store = store;
        this.account = AccountManager.get(host);
        this.ui = ui;
    }

    private String text(int id) { return host.getString(id); }
    private void stale() { Toast.makeText(host, R.string.device_stale, Toast.LENGTH_SHORT).show(); }

    void connect(Entry entry, ConnectionMode mode) {
        if (entry.account != null) {
            JSONObject live = entry.account.resolve(account.state());
            if (live == null) { stale(); return; }
            if (!DeviceRoute.available(live)) { details(entry); return; }
            if (mode == ConnectionMode.FILES) {
                AccountFilesActivity.open(host, entry.account, entry.title);
            } else {
                SessionActivity.launchDevice(host, entry.account, entry.title, entry.recordId(),
                        mode == ConnectionMode.VIEW, mode == ConnectionMode.APPLICATIONS);
            }
            return;
        }
        DeviceRecord saved = entry.saved == null ? null : store.findById(entry.saved.id);
        if (entry.saved != null && saved == null) { stale(); return; }
        DiscoveredHost nearby = entry.nearby;
        if (nearby != null && (saved == null || DeviceRecordStore.acceptsNearbyAddress(saved, nearby.deviceId))) {
            if (!host.isNearby(nearby)) { stale(); return; }
            Intent intent = mode.apply(new Intent(host, SessionActivity.class))
                    .putExtra("nearby.host", nearby.host).putExtra("nearby.port", nearby.port)
                    .putExtra("nearby.name", nearby.serviceName).putExtra("nearby.id", nearby.deviceId);
            if (saved != null) intent.putExtra(SessionActivity.EXTRA_RECORD_ID, saved.id);
            host.startActivity(intent);
            host.overridePendingTransition(R.anim.qd_sheet_in, R.anim.qd_route_hold);
        } else if (saved != null) {
            host.launchSession(saved, mode);
        }
    }

    void more(Entry entry) {
        DeviceRoute route = entry.account;
        JSONObject peer = route == null ? null : route.resolve(account.state());
        if (route != null && peer == null) { stale(); return; }
        DeviceRecord saved = entry.saved;
        boolean available = route == null || DeviceRoute.available(peer);
        boolean apps = peer == null || "macOS".equals(DeviceDetailsActivity.platform(peer));
        ActionSheet sheet = new ActionSheet(host, entry.title, entry.subtitle);
        sheet.item(Icon.MONITOR, text(R.string.device_details), true, () -> details(entry));
        sheet.item(Icon.FILES, text(R.string.device_files), available, () -> connect(entry, ConnectionMode.FILES));
        sheet.item(Icon.EYE, text(R.string.device_view), available, () -> connect(entry, ConnectionMode.VIEW));
        sheet.item(Icon.APPS, text(R.string.device_apps), available && apps, () -> connect(entry, ConnectionMode.APPLICATIONS));
        boolean wake = saved != null && !saved.wolMac.isEmpty();
        sheet.item(Icon.POWER, text(R.string.device_wake), wake, () -> host.triggerWakeOnLan(saved));
        if (route != null && directory.available()) {
            sheet.item(Icon.EDIT, text(R.string.device_profile), true, () -> {
                JSONObject live = route.resolve(account.state());
                if (live == null || !directory.available()) stale();
                else directory.openDevice(ui, live, null);
            });
        }
        if (saved != null) {
            sheet.item(Icon.EDIT, text(R.string.edit_connection), true, () -> host.editConnection(saved));
            sheet.item(Icon.TRASH, text(R.string.device_delete), true, true, () -> host.confirmDelete(saved));
        } else if (entry.nearby != null) {
            sheet.item(Icon.PLUS, text(R.string.device_save_nearby), true, () -> host.saveNearby(entry.nearby));
        }
        if (route != null) {
            sheet.item(Icon.TRASH, text(R.string.device_remove), true, true, () -> remove(entry));
        }
        sheet.show();
    }

    private void details(Entry entry) {
        if (entry.account != null) {
            if (entry.account.resolve(account.state()) == null) { stale(); return; }
            DeviceDetailsActivity.open(host, entry.account, entry.recordId());
            return;
        }
        DeviceRecord rec = entry.saved;
        StringBuilder body = new StringBuilder(entry.subtitle);
        if (rec != null) {
            if (!rec.wolMac.isEmpty()) body.append("\n\n").append(text(R.string.device_wake)).append("\n").append(rec.wolMac);
            body.append("\n\n").append(text(R.string.device_settings)).append("\n")
                    .append(rec.longestEdge).append(" px · ").append(rec.framesPerSecond).append(" fps · ").append(rec.megabits).append(" Mbps");
        }
        ui.alert().setTitle(entry.title).setMessage(body)
                .setPositiveButton(R.string.device_connect, (d, which) -> connect(entry, ConnectionMode.DESKTOP))
                .setNegativeButton(android.R.string.cancel, null).show();
    }

    private void remove(Entry entry) {
        if (entry.account.resolve(account.state()) == null) { stale(); return; }
        ui.alert().setTitle(R.string.device_remove)
                .setMessage(host.getString(R.string.device_remove_confirm, entry.title))
                .setNegativeButton(android.R.string.cancel, null)
                .setPositiveButton(R.string.device_remove_action, (dialog, which) -> {
                    if (entry.account.resolve(account.state()) == null) { stale(); return; }
                    try {
                        account.call("account.devices.remove", new JSONObject().put("uuid", entry.account.uuid()), (result, error) -> {
                            if (!host.isDestroyed() && !error.isEmpty()) Toast.makeText(host, error, Toast.LENGTH_LONG).show();
                        });
                    } catch (JSONException invalid) { stale(); }
                }).show();
    }
}
