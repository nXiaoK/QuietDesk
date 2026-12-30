package local.quietdesk.mobile.net;

import java.io.IOException;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.InterfaceAddress;
import java.net.NetworkInterface;
import java.util.ArrayList;
import java.util.Enumeration;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import local.quietdesk.mobile.MobileStrings;
import local.quietdesk.mobile.R;

/**
 * IEEE 802.3 Wake-on-LAN magic packet builder and UDP broadcast sender.
 */
public final class WakeOnLan {
    private WakeOnLan() {}

    public static byte[] parseMac(String raw) {
        if (raw == null) {
            throw new IllegalArgumentException(MobileStrings.get(R.string.wol_mac_required));
        }
        String trimmed = raw.trim();
        if (trimmed.isEmpty()) {
            throw new IllegalArgumentException(MobileStrings.get(R.string.wol_mac_required));
        }
        String cleaned = trimmed.replace(":", "").replace("-", "").replace(".", "");
        if (cleaned.length() != 12) {
            throw new IllegalArgumentException(MobileStrings.get(R.string.wol_mac_length));
        }
        byte[] mac = new byte[6];
        boolean allZero = true;
        boolean allFf = true;
        for (int i = 0; i < 6; i++) {
            String pair = cleaned.substring(i * 2, i * 2 + 2);
            int val;
            try {
                val = Integer.parseInt(pair, 16);
            } catch (NumberFormatException e) {
                throw new IllegalArgumentException(MobileStrings.get(R.string.wol_mac_invalid));
            }
            mac[i] = (byte) val;
            if (val != 0) {
                allZero = false;
            }
            if (val != 0xFF) {
                allFf = false;
            }
        }
        if (allZero || allFf || (mac[0] & 0x01) != 0) {
            throw new IllegalArgumentException(MobileStrings.get(R.string.wol_mac_unicast));
        }
        return mac;
    }

    public static String formatMac(byte[] mac) {
        return String.format(
                Locale.US,
                "%02X:%02X:%02X:%02X:%02X:%02X",
                mac[0] & 0xFF,
                mac[1] & 0xFF,
                mac[2] & 0xFF,
                mac[3] & 0xFF,
                mac[4] & 0xFF,
                mac[5] & 0xFF);
    }

    public static byte[] buildMagicPacket(byte[] mac) {
        byte[] packet = new byte[102];
        for (int i = 0; i < 6; i++) {
            packet[i] = (byte) 0xFF;
        }
        for (int rep = 0; rep < 16; rep++) {
            System.arraycopy(mac, 0, packet, 6 + rep * 6, 6);
        }
        return packet;
    }

    public static List<String> send(String rawMac, int port) throws IOException {
        byte[] mac = parseMac(rawMac);
        byte[] payload = buildMagicPacket(mac);
        int targetPort = (port > 0 && port <= 65535) ? port : 9;

        Set<String> broadcasts = new LinkedHashSet<>();
        try {
            Enumeration<NetworkInterface> ifaces = NetworkInterface.getNetworkInterfaces();
            while (ifaces != null && ifaces.hasMoreElements()) {
                NetworkInterface nif = ifaces.nextElement();
                if (!nif.isUp() || nif.isLoopback()) {
                    continue;
                }
                for (InterfaceAddress ia : nif.getInterfaceAddresses()) {
                    InetAddress bcast = ia.getBroadcast();
                    if (bcast instanceof Inet4Address) {
                        broadcasts.add(bcast.getHostAddress());
                    }
                }
            }
        } catch (Exception ignored) {
        }
        broadcasts.add("255.255.255.255");

        List<String> delivered = new ArrayList<>();
        IOException firstError = null;
        try (DatagramSocket socket = new DatagramSocket()) {
            socket.setBroadcast(true);
            for (String ip : broadcasts) {
                try {
                    InetAddress target = InetAddress.getByName(ip);
                    DatagramPacket dgram = new DatagramPacket(payload, payload.length, target, targetPort);
                    socket.send(dgram);
                    delivered.add(ip + ":" + targetPort);
                } catch (IOException e) {
                    if (firstError == null) {
                        firstError = e;
                    }
                }
            }
        }
        if (delivered.isEmpty()) {
            throw firstError != null ? firstError : new IOException(MobileStrings.get(R.string.wol_broadcast_failed));
        }
        return delivered;
    }
}
