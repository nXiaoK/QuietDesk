package local.quietdesk.mobile.storage;

import android.content.Context;
import android.os.Build;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.UUID;
import local.quietdesk.mobile.MobileStrings;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.account.AccountAddress;
import local.quietdesk.mobile.net.LanDiscovery;
import local.quietdesk.mobile.net.WakeOnLan;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

public final class DeviceRecordStore {
    private final File storageFile;
    public final SecureCredentialStore secrets;
    public final RelayNodeStore relays;
    private String viewerDeviceId;
    private final List<DeviceRecord> records = new ArrayList<>();

    public DeviceRecordStore(Context context) {
        Context app = context.getApplicationContext();
        this.storageFile = new File(app.getFilesDir(), "devices.json");
        this.secrets = new SecureCredentialStore(app);
        this.relays = RelayNodeStore.shared(app, this.secrets);
        load();
    }

    public synchronized String viewerDeviceId() {
        return viewerDeviceId;
    }

    public static String storedViewerDeviceId(Context context) {
        try {
            return readDocument(new File(context.getFilesDir(), "devices.json")).optString("viewerDeviceId", "");
        } catch (IOException | JSONException unavailable) {
            return "";
        }
    }

    public String viewerDeviceName() {
        String model = Build.MODEL != null ? Build.MODEL.trim() : "";
        return model.isEmpty() ? "QuietDesk Android" : model;
    }

    public synchronized List<DeviceRecord> list() {
        List<DeviceRecord> copy = new ArrayList<>(records);
        Collections.sort(copy, (a, b) -> Long.compare(b.lastConnectedEpochMs, a.lastConnectedEpochMs));
        return copy;
    }

    public synchronized DeviceRecord findById(String id) {
        if (id == null) {
            return null;
        }
        for (DeviceRecord rec : records) {
            if (rec.id.equals(id)) {
                return rec;
            }
        }
        return null;
    }

    public synchronized DeviceRecord matchDiscovered(LanDiscovery.DiscoveredHost host) {
        if (!host.deviceId.isEmpty()) {
            for (DeviceRecord rec : records) {
                if (host.deviceId.equalsIgnoreCase(rec.remoteDeviceId)) {
                    return rec;
                }
            }
        }
        for (DeviceRecord rec : records) {
            if (rec.port == host.port && rec.address.equalsIgnoreCase(host.host)) {
                return rec;
            }
        }
        return null;
    }

    public synchronized DeviceRecord upsert(
            String editingId,
            String name,
            String address,
            int port,
            String pairingCode,
            boolean tcpOnly,
            String wolMac,
            String remoteDeviceId,
            String relayStrategy,
            String relayEndpoint,
            String relayDeviceId,
            boolean resetApproval, String selectedAccountRelayID) throws Exception {
        String cleanAddr = address == null ? "" : address.trim();
        String cleanStrategy = (relayStrategy == null || relayStrategy.isEmpty()) ? "direct" : relayStrategy;
        String cleanRelayEp = RelayNodeStore.normalizeEndpoint(relayEndpoint);
        String cleanRelayDev = relayDeviceId == null ? "" : relayDeviceId.trim();
        boolean relayOnly = "relay".equals(cleanStrategy);

        if (!relayOnly && (cleanAddr.isEmpty() || port <= 0 || port > 65535)) {
            throw new IllegalArgumentException(MobileStrings.get(R.string.record_address_invalid));
        }
        if (!"direct".equals(cleanStrategy)) {
            if (cleanRelayEp.isEmpty()) {
                throw new IllegalArgumentException(MobileStrings.get(R.string.record_relay_required));
            }
            try {
                UUID.fromString(cleanRelayDev);
            } catch (Exception e) {
                throw new IllegalArgumentException(MobileStrings.get(R.string.record_uuid_required));
            }
        } else {
            cleanRelayEp = "";
            cleanRelayDev = "";
        }

        int effectivePort = (port > 0 && port <= 65535) ? port : 5908;
        String normalizedWol = "";
        if (wolMac != null && !wolMac.trim().isEmpty()) {
            normalizedWol = WakeOnLan.formatMac(WakeOnLan.parseMac(wolMac));
        }
        long now = System.currentTimeMillis();
        DeviceRecord target = null;
        for (DeviceRecord rec : records) {
            if (editingId != null) {
                if (editingId.equals(rec.id)) {
                    target = rec;
                    break;
                }
                continue;
            }
            if (remoteDeviceId != null && !remoteDeviceId.isEmpty() && remoteDeviceId.equalsIgnoreCase(rec.remoteDeviceId)) {
                target = rec;
                break;
            }
            if (!cleanRelayDev.isEmpty() && cleanRelayDev.equalsIgnoreCase(rec.relayDeviceId)) {
                target = rec;
                break;
            }
            if (!cleanAddr.isEmpty() && rec.port == effectivePort && rec.address.equalsIgnoreCase(cleanAddr)) {
                target = rec;
                break;
            }
        }

        String accountRelayID = cleanRelayEp.isEmpty() ? "" : selectedAccountRelayID;
        if (!cleanRelayEp.isEmpty() && relays.resolve(cleanRelayEp, accountRelayID) == null) {
            throw new IllegalArgumentException(MobileStrings.get(R.string.relay_replaced));
        }
        String recordId = target != null ? target.id : UUID.randomUUID().toString();
        boolean requestApproval = pairingCode == null || pairingCode.trim().isEmpty();
        if (requestApproval) {
            secrets.deletePairingCode(recordId);
            boolean destinationChanged = target != null && (!target.address.equalsIgnoreCase(cleanAddr)
                    || target.port != effectivePort || !target.relayEndpoint.equals(cleanRelayEp)
                    || !target.accountRelayID.equals(accountRelayID)
                    || !target.relayDeviceId.equalsIgnoreCase(cleanRelayDev));
            if (resetApproval || destinationChanged) {
                secrets.deleteApprovedConnection(recordId);
            }
        } else {
            secrets.savePairingCode(recordId, pairingCode);
            secrets.deleteApprovedConnection(recordId);
        }

        if (target != null) {
            target.address = cleanAddr;
            target.port = effectivePort;
            if (name != null && !name.trim().isEmpty()) {
                target.name = name.trim();
            }
            target.tcpOnly = tcpOnly;
            target.wolMac = normalizedWol;
            target.relayStrategy = cleanStrategy;
            target.relayEndpoint = cleanRelayEp;
            target.relayDeviceId = cleanRelayDev;
            if (remoteDeviceId != null && !remoteDeviceId.isEmpty()) {
                target.remoteDeviceId = remoteDeviceId;
            }
            target.lastConnectedEpochMs = now;
        } else {
            String fallbackTitle = cleanAddr.isEmpty() ? MobileStrings.get(R.string.record_relay_device, cleanRelayDev.substring(0, 8)) : cleanAddr;
            String resolvedName = (name == null || name.trim().isEmpty()) ? fallbackTitle : name.trim();
            target = new DeviceRecord(
                    recordId,
                    resolvedName,
                    cleanAddr,
                    effectivePort,
                    remoteDeviceId,
                    tcpOnly,
                    1920,
                    60,
                    12,
                    normalizedWol,
                    cleanStrategy,
                    cleanRelayEp,
                    cleanRelayDev,
                    now);
            records.add(0, target);
        }
        target.requestApproval = requestApproval;
        target.accountRelayID = accountRelayID;
        persistLocked();
        return target;
    }

    public synchronized void updateConfirmedHost(String recordId, String remoteName, String remoteDeviceId) {
        DeviceRecord rec = findById(recordId);
        if (rec == null) {
            return;
        }
        if (remoteName != null && !remoteName.trim().isEmpty()) {
            rec.name = remoteName.trim();
        }
        if (remoteDeviceId != null && !remoteDeviceId.trim().isEmpty()) {
            rec.remoteDeviceId = remoteDeviceId.trim();
        }
        rec.lastConnectedEpochMs = System.currentTimeMillis();
        persistLocked();
    }

    public synchronized DeviceRecord saveAccount(String editingId, int nid, String name, boolean tcpOnly)
            throws IOException, JSONException {
        String address = "qd:" + nid;
        DeviceRecord existing = findById(editingId);
        if (existing == null || AccountAddress.deviceId(existing.address) == 0) {
            existing = records.stream().filter(item -> AccountAddress.deviceId(item.address) == nid).findFirst().orElse(null);
        }
        long now = System.currentTimeMillis();
        String title = name.trim();
        DeviceRecord record = existing == null
                ? new DeviceRecord(UUID.randomUUID().toString(), address, address, 5908, "",
                        tcpOnly, 1920, 60, 12, "", "direct", "", "", now)
                : DeviceRecord.fromJson(existing.toJson());
        record.address = address;
        if (!title.isEmpty()) record.name = title;
        record.tcpOnly = tcpOnly;
        record.lastConnectedEpochMs = now;
        int index = existing == null ? 0 : records.indexOf(existing);
        if (existing == null) {
            records.add(0, record);
        } else {
            records.set(index, record);
        }
        try {
            persistAtomically(encodedRecords());
        } catch (IOException | JSONException failure) {
            if (existing == null) records.remove(index);
            else records.set(index, existing);
            throw failure;
        }
        return record;
    }

    private void persistAtomically(byte[] encoded) throws IOException {
        File temporary = File.createTempFile("devices-save-", ".tmp", storageFile.getParentFile());
        try {
            try (FileOutputStream output = new FileOutputStream(temporary)) {
                output.write(encoded);
                output.getFD().sync();
            }
            Files.move(temporary.toPath(), storageFile.toPath(), StandardCopyOption.ATOMIC_MOVE,
                    StandardCopyOption.REPLACE_EXISTING);
        } finally {
            temporary.delete();
        }
    }

    /** Explicit in-session saves can only add a fresh record. Never repurpose a
     * pairing code or change a saved destination because an IP was reused. */
    public synchronized DeviceRecord saveTemporary(DeviceRecord source, String name, String authenticatedID,
            SecureCredentialStore.ApprovedConnection nearby, JSONObject idGrant) throws Exception {
        int nid = AccountAddress.deviceId(source.address);
        if (!source.id.isEmpty() || !"direct".equals(source.relayStrategy) || source.address.trim().isEmpty()
                || source.port < 1 || source.port > 65535 || nid == 0 && (nearby == null || idGrant != null
                || AccountAddress.hasPrefix(source.address) || !source.requestApproval || !acceptsNearbyAddress(source, authenticatedID))
                || nid != 0 && nearby != null) throw new IllegalArgumentException();

        // Re-read just before writing. A second window may have edited the
        // list during a long connection. Preserve unrelated and future fields.
        JSONObject document = readDocument(storageFile);
        if (!viewerDeviceId.equals(document.getString("viewerDeviceId"))) throw new IOException();
        JSONArray rows = document.getJSONArray("records");
        List<DeviceRecord> latest = new ArrayList<>();
        for (int i = 0; i < rows.length(); i++) {
            DeviceRecord previous = DeviceRecord.fromJson(rows.getJSONObject(i));
            if (nid != 0 ? AccountAddress.deviceId(previous.address) == nid :
                    previous.remoteDeviceId.equalsIgnoreCase(authenticatedID)
                    || (previous.port == source.port && previous.address.equalsIgnoreCase(source.address))) {
                throw new java.nio.file.FileAlreadyExistsException("devices");
            }
            latest.add(previous);
        }

        String id = UUID.randomUUID().toString();
        DeviceRecord saved = new DeviceRecord(id, name, nid == 0 ? source.address : "qd:" + nid,
                nid == 0 ? source.port : 5908, nid == 0 ? authenticatedID : "", source.tcpOnly, source.longestEdge,
                source.framesPerSecond, source.megabits, "", "direct", "", "", System.currentTimeMillis());
        saved.requestApproval = nid == 0;
        rows.put(saved.toJson());
        try {
            if (nearby != null) secrets.saveApprovedConnection(id, nearby);
            if (idGrant != null) secrets.saveIDApproval(id, nid, idGrant);
            persistAtomically(document.toString().getBytes(StandardCharsets.UTF_8));
        } catch (Exception failure) {
            if (nearby != null || idGrant != null) secrets.deleteApprovedConnection(id);
            throw failure;
        }
        records.clear();
        records.addAll(latest);
        records.add(saved);
        return saved;
    }

    public static boolean acceptsNearbyAddress(DeviceRecord record, String expectedId) {
        return record != null && expectedId != null && !expectedId.isEmpty()
                && record.remoteDeviceId.equalsIgnoreCase(expectedId)
                && !AccountAddress.hasPrefix(record.address) && !"relay".equals(record.relayStrategy);
    }

    public synchronized void updateEndpoint(String recordId, String confirmedId, String host, int port) {
        DeviceRecord rec = findById(recordId);
        if (!acceptsNearbyAddress(rec, confirmedId)) return;
        rec.address = host;
        rec.port = port;
        rec.lastConnectedEpochMs = System.currentTimeMillis();
        persistLocked();
    }

    public synchronized void remove(String recordId) {
        records.removeIf(r -> r.id.equals(recordId));
        secrets.deletePairingCode(recordId);
        secrets.deleteApprovedConnection(recordId);
        persistLocked();
    }

    /** Reload writes made by a viewer or editor while the list was in the background. */
    public void refresh() { load(); }

    private synchronized void load() {
        records.clear();
        if (storageFile.exists()) {
            try {
                JSONObject root = readDocument(storageFile);
                viewerDeviceId = root.optString("viewerDeviceId", "");
                JSONArray arr = root.optJSONArray("records");
                if (arr != null) {
                    for (int i = 0; i < arr.length(); i++) {
                        JSONObject item = arr.optJSONObject(i);
                        if (item != null) {
                            records.add(DeviceRecord.fromJson(item));
                        }
                    }
                }
            } catch (Exception ignored) {
            }
        }
        if (viewerDeviceId == null || viewerDeviceId.isEmpty()) {
            viewerDeviceId = UUID.randomUUID().toString();
            persistLocked();
        }
    }

    private static JSONObject readDocument(File path) throws IOException, JSONException {
        try (FileInputStream in = new FileInputStream(path);
                ByteArrayOutputStream out = new ByteArrayOutputStream()) {
            byte[] buf = new byte[4096];
            int n;
            while ((n = in.read(buf)) > 0) {
                out.write(buf, 0, n);
            }
            return new JSONObject(new String(out.toByteArray(), StandardCharsets.UTF_8));
        }
    }

    private void persistLocked() {
        try {
            byte[] bytes = encodedRecords();
            File tmp = new File(storageFile.getParentFile(), "devices.json.tmp");
            try (FileOutputStream fos = new FileOutputStream(tmp)) {
                fos.write(bytes);
                fos.getFD().sync();
            }
            if (!tmp.renameTo(storageFile)) {
                try (FileOutputStream fos = new FileOutputStream(storageFile)) {
                    fos.write(bytes);
                    fos.getFD().sync();
                }
                //noinspection ResultOfMethodCallIgnored
                tmp.delete();
            }
        } catch (Exception ignored) {
        }
    }

    private byte[] encodedRecords() throws JSONException {
        JSONObject root = new JSONObject();
        root.put("viewerDeviceId", viewerDeviceId);
        JSONArray rows = new JSONArray();
        for (DeviceRecord record : records) rows.put(record.toJson());
        root.put("records", rows);
        return root.toString().getBytes(StandardCharsets.UTF_8);
    }
}
