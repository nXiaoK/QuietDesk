package local.quietdesk.mobile.net;

import android.content.Context;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.net.wifi.WifiManager;
import android.os.Handler;
import android.os.Looper;
import java.net.Inet4Address;
import java.net.Inet6Address;
import java.net.InetAddress;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Discovers `_quietdesk._tcp.` hosts on the local network via Android NsdManager.
 */
public final class LanDiscovery {
    private static final String SERVICE_TYPE = "_quietdesk._tcp.";

    public static final class DiscoveredHost {
        public final String serviceName;
        public final String host;
        public final int port;
        public final String deviceId;

        public DiscoveredHost(String serviceName, String host, int port, String deviceId) {
            this.serviceName = serviceName;
            this.host = host;
            this.port = port;
            this.deviceId = deviceId == null ? "" : deviceId;
        }

        public String key() {
            if (!deviceId.isEmpty()) {
                return "id:" + deviceId.toLowerCase();
            }
            return "ep:" + serviceName.toLowerCase() + "|" + host.toLowerCase() + ":" + port;
        }

        public String endpointLabel() {
            return host.contains(":") ? "[" + host + "]:" + port : host + ":" + port;
        }
    }

    public interface Listener {
        void onHostsUpdated(List<DiscoveredHost> hosts);
    }

    private final Context appContext;
    private final Listener listener;
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final Map<String, DiscoveredHost> byServiceName = new LinkedHashMap<>();

    private NsdManager nsdManager;
    private NsdManager.DiscoveryListener discoveryListener;
    private WifiManager.MulticastLock multicastLock;
    private boolean running;

    public LanDiscovery(Context context, Listener listener) {
        this.appContext = context.getApplicationContext();
        this.listener = listener;
    }

    public synchronized void start() {
        if (running) {
            return;
        }
        nsdManager = (NsdManager) appContext.getSystemService(Context.NSD_SERVICE);
        if (nsdManager == null) {
            return;
        }
        WifiManager wifi = (WifiManager) appContext.getSystemService(Context.WIFI_SERVICE);
        if (wifi != null) {
            multicastLock = wifi.createMulticastLock("quietdesk-lan-mdns");
            multicastLock.setReferenceCounted(false);
            try {
                multicastLock.acquire();
            } catch (SecurityException ignored) {
                // Continue best-effort even if OEM restricts multicast lock.
            }
        }

        discoveryListener = new NsdManager.DiscoveryListener() {
            @Override
            public void onStartDiscoveryFailed(String serviceType, int errorCode) {}

            @Override
            public void onStopDiscoveryFailed(String serviceType, int errorCode) {}

            @Override
            public void onDiscoveryStarted(String serviceType) {}

            @Override
            public void onDiscoveryStopped(String serviceType) {}

            @Override
            public void onServiceFound(NsdServiceInfo serviceInfo) {
                resolveService(serviceInfo);
            }

            @Override
            public void onServiceLost(NsdServiceInfo serviceInfo) {
                String name = serviceInfo.getServiceName();
                mainHandler.post(() -> {
                    byServiceName.remove(name);
                    publishSnapshot();
                });
            }
        };

        try {
            nsdManager.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, discoveryListener);
            running = true;
        } catch (Exception ignored) {
            releaseMulticast();
        }
    }

    public synchronized void stop() {
        if (!running) {
            return;
        }
        running = false;
        if (nsdManager != null && discoveryListener != null) {
            try {
                nsdManager.stopServiceDiscovery(discoveryListener);
            } catch (Exception ignored) {
            }
        }
        discoveryListener = null;
        releaseMulticast();
    }

    @SuppressWarnings("deprecation")
    private void resolveService(NsdServiceInfo found) {
        NsdManager mgr = nsdManager;
        if (mgr == null) {
            return;
        }
        try {
            mgr.resolveService(found, new NsdManager.ResolveListener() {
                @Override
                public void onResolveFailed(NsdServiceInfo serviceInfo, int errorCode) {}

                @Override
                public void onServiceResolved(NsdServiceInfo resolved) {
                    InetAddress addr = resolved.getHost();
                    int port = resolved.getPort();
                    if (addr == null || port <= 0 || addr.isAnyLocalAddress() || addr.isLoopbackAddress() || addr.isMulticastAddress()) {
                        return;
                    }
                    if (addr instanceof Inet6Address && addr.isLinkLocalAddress()) {
                        return;
                    }
                    String hostLiteral = addr.getHostAddress();
                    if (hostLiteral == null || hostLiteral.isEmpty()) {
                        return;
                    }
                    int zoneIdx = hostLiteral.indexOf('%');
                    if (zoneIdx > 0) {
                        hostLiteral = hostLiteral.substring(0, zoneIdx);
                    }

                    String deviceId = "";
                    Map<String, byte[]> attrs = resolved.getAttributes();
                    if (attrs != null && attrs.containsKey("id") && attrs.get("id") != null) {
                        deviceId = new String(attrs.get("id"), StandardCharsets.UTF_8).trim();
                    }

                    final DiscoveredHost item = new DiscoveredHost(
                            resolved.getServiceName(),
                            hostLiteral,
                            port,
                            deviceId);
                    final boolean isIpv4 = addr instanceof Inet4Address;
                    mainHandler.post(() -> {
                        DiscoveredHost prev = byServiceName.get(item.serviceName);
                        if (prev == null || isIpv4 || prev.host.contains(":")) {
                            byServiceName.put(item.serviceName, item);
                            publishSnapshot();
                        }
                    });
                }
            });
        } catch (Exception ignored) {
        }
    }

    private void publishSnapshot() {
        Map<String, DiscoveredHost> dedup = new LinkedHashMap<>();
        for (DiscoveredHost item : byServiceName.values()) {
            String k = item.key();
            DiscoveredHost existing = dedup.get(k);
            if (existing == null || (!item.host.contains(":") && existing.host.contains(":"))) {
                dedup.put(k, item);
            }
        }
        List<DiscoveredHost> out = new ArrayList<>(dedup.values());
        Collections.sort(out, Comparator.comparing(a -> a.serviceName.toLowerCase()));
        listener.onHostsUpdated(out);
    }

    private void releaseMulticast() {
        if (multicastLock != null) {
            try {
                if (multicastLock.isHeld()) {
                    multicastLock.release();
                }
            } catch (Exception ignored) {
            }
            multicastLock = null;
        }
    }
}
