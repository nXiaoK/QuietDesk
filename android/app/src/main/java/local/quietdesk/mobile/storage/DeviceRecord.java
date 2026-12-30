package local.quietdesk.mobile.storage;

import org.json.JSONException;
import org.json.JSONObject;
import local.quietdesk.mobile.MobileStrings;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.account.AccountAddress;

public final class DeviceRecord {
    public final String id;
    public String name;
    public String address;
    public int port;
    public String remoteDeviceId;
    public boolean tcpOnly;
    public boolean requestApproval;
    public int longestEdge;
    public int framesPerSecond;
    public int megabits;
    public String wolMac;
    public String relayStrategy; // "direct", "automatic", "relay"
    public String relayEndpoint;
    public String relayDeviceId;
    public String accountRelayID = "";
    public long lastConnectedEpochMs;

    public DeviceRecord(
            String id,
            String name,
            String address,
            int port,
            String remoteDeviceId,
            boolean tcpOnly,
            int longestEdge,
            int framesPerSecond,
            int megabits,
            String wolMac,
            String relayStrategy,
            String relayEndpoint,
            String relayDeviceId,
            long lastConnectedEpochMs) {
        this.id = id;
        this.name = name;
        this.address = address == null ? "" : address;
        this.port = port;
        this.remoteDeviceId = remoteDeviceId == null ? "" : remoteDeviceId;
        this.tcpOnly = tcpOnly;
        this.longestEdge = longestEdge > 0 ? longestEdge : 1920;
        this.framesPerSecond = framesPerSecond > 0 ? framesPerSecond : 60;
        this.megabits = megabits > 0 ? megabits : 12;
        this.wolMac = wolMac == null ? "" : wolMac;
        this.relayStrategy = (relayStrategy == null || relayStrategy.isEmpty()) ? "direct" : relayStrategy;
        this.relayEndpoint = relayEndpoint == null ? "" : relayEndpoint;
        this.relayDeviceId = relayDeviceId == null ? "" : relayDeviceId;
        this.lastConnectedEpochMs = lastConnectedEpochMs;
    }

    public String displayTitle() {
        if (name != null && !name.trim().isEmpty()) {
            return name;
        }
        return address.isEmpty() ? MobileStrings.get(R.string.record_relay_device, relayDeviceId) : address;
    }

    public String endpointLabel() {
        if (AccountAddress.deviceId(address) != 0) return address;
        if (address.isEmpty() && !relayEndpoint.isEmpty()) {
            return MobileStrings.get(R.string.record_relay_only, relayEndpoint);
        }
        String base = address.contains(":")
                ? "[" + address + "]:" + port
                : address + ":" + port;
        if ("automatic".equals(relayStrategy)) {
            return MobileStrings.get(R.string.record_relay_automatic, base);
        }
        if ("relay".equals(relayStrategy)) {
            return MobileStrings.get(R.string.record_relay_forced, base);
        }
        return base;
    }

    public JSONObject toJson() throws JSONException {
        JSONObject obj = new JSONObject();
        obj.put("id", id);
        obj.put("name", name);
        obj.put("address", address);
        obj.put("port", port);
        obj.put("remoteDeviceId", remoteDeviceId);
        obj.put("tcpOnly", tcpOnly);
        if (requestApproval) obj.put("requestApproval", true);
        obj.put("longestEdge", longestEdge);
        obj.put("framesPerSecond", framesPerSecond);
        obj.put("megabits", megabits);
        obj.put("wolMac", wolMac);
        obj.put("relayStrategy", relayStrategy);
        obj.put("relayEndpoint", relayEndpoint);
        obj.put("relayDeviceId", relayDeviceId);
        if (!accountRelayID.isEmpty()) obj.put("accountRelayID", accountRelayID);
        obj.put("lastConnectedEpochMs", lastConnectedEpochMs);
        return obj;
    }

    public static DeviceRecord fromJson(JSONObject obj) throws JSONException {
        DeviceRecord record = new DeviceRecord(
                obj.getString("id"),
                obj.optString("name", ""),
                obj.optString("address", ""),
                obj.optInt("port", 5908),
                obj.optString("remoteDeviceId", ""),
                obj.optBoolean("tcpOnly", false),
                obj.optInt("longestEdge", 1920),
                obj.optInt("framesPerSecond", 60),
                obj.optInt("megabits", 12),
                obj.optString("wolMac", ""),
                obj.optString("relayStrategy", "direct"),
                obj.optString("relayEndpoint", ""),
                obj.optString("relayDeviceId", ""),
                obj.optLong("lastConnectedEpochMs", 0L));
        record.requestApproval = obj.optBoolean("requestApproval", false);
        record.accountRelayID = obj.optString("accountRelayID", "");
        return record;
    }
}
