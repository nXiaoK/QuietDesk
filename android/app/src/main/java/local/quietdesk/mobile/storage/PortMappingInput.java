package local.quietdesk.mobile.storage;

import android.net.InetAddresses;

/** Mirrors PortMappingTarget in the native core without resolving hostnames. */
public final class PortMappingInput {
    private PortMappingInput() {}

    public static int port(String raw, boolean local) {
        String text = raw.trim();
        if (!text.matches("[0-9]{1,5}")) return -1;
        int port = Integer.parseInt(text);
        return port >= (local ? 0 : 1) && port <= 65535 ? port : -1;
    }

    public static boolean validTarget(String raw) {
        String address = raw.trim();
        if (address.startsWith("[") && address.endsWith("]")) address = address.substring(1, address.length() - 1);
        if (address.isEmpty() || address.contains("%")) return false;
        try {
            var ip = InetAddresses.parseNumericAddress(address);
            byte[] bytes = ip.getAddress();
            if (bytes.length == 4 && !address.contains(":")) {
                return ip.getHostAddress().equals(address) && (ip.isLoopbackAddress() || ip.isSiteLocalAddress());
            }
            return bytes.length == 16 && (ip.isLoopbackAddress() || (bytes[0] & 0xFE) == 0xFC);
        } catch (IllegalArgumentException invalid) { return false; }
    }
}
