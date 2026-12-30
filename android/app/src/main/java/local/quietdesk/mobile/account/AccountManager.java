package local.quietdesk.mobile.account;

import android.app.Activity;
import android.app.Application;
import android.content.Context;
import android.content.SharedPreferences;
import android.content.pm.PackageInfo;
import android.net.ConnectivityManager;
import android.net.LinkAddress;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import java.io.File;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.LinkedHashSet;
import java.util.Set;
import java.util.concurrent.Executors;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.atomic.AtomicLong;
import local.quietdesk.mobile.MobileStrings;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.core.NativeBridge;
import local.quietdesk.mobile.storage.SecureCredentialStore;
import local.quietdesk.mobile.storage.DeviceRecordStore;
import org.json.JSONArray;
import org.json.JSONObject;

/** Owns the single account kernel for this application process. */
public final class AccountManager implements Application.ActivityLifecycleCallbacks {
    public interface Listener {
        void changed(JSONObject state, String failure);
    }

    public interface Completion {
        void finished(JSONObject result, String error);
    }

    private static AccountManager instance;
    private final Application app;
    private final SharedPreferences preferences;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final ExecutorService commands = Executors.newSingleThreadExecutor();
    private final ExecutorService lifecycle = Executors.newSingleThreadExecutor();
    private final AndroidExitReports exitReports;
    private final AtomicLong nextID = new AtomicLong(1);
    private final AtomicLong instanceGeneration = new AtomicLong();
    private final Set<Listener> listeners = new HashSet<>();
    private volatile JSONObject state = new JSONObject();
    private String failure = "";
    private volatile boolean ready;
    private boolean starting;
    private int visibleActivities;
    private boolean hostServiceRunning;
    private boolean closeAfterHost;
    private volatile boolean foreground;
    private record HostEndpoint(int port, boolean udp) {}
    private volatile HostEndpoint host = new HostEndpoint(0, false);
    private long revision = -1;
    private String publishedHost = "";
    private long hostGeneration = -1;
    private final Runnable poll = this::pollState;
    private final Runnable suspend = this::refreshForeground;
    private final Runnable networkChanged = this::notifyNetworkChanged;

    public static synchronized AccountManager get(Context context) {
        if (instance == null) instance = new AccountManager((Application) context.getApplicationContext());
        return instance;
    }

    private AccountManager(Application application) {
        app = application;
        exitReports = new AndroidExitReports(app, params -> request("account.telemetry.send", params));
        preferences = app.getSharedPreferences("quietdesk_account", Context.MODE_PRIVATE);
        app.registerActivityLifecycleCallbacks(this);
        ConnectivityManager manager = app.getSystemService(ConnectivityManager.class);
        if (manager != null) {
            try {
                manager.registerDefaultNetworkCallback(new ConnectivityManager.NetworkCallback() {
                    @Override public void onAvailable(Network network) { scheduleNetworkChanged(); }
                    @Override public void onLost(Network network) { scheduleNetworkChanged(); }
                    @Override public void onLinkPropertiesChanged(Network network, LinkProperties properties) { scheduleNetworkChanged(); }
                });
            } catch (RuntimeException ignored) { }
        }
    }

    // 默认网络变化（Wi‑Fi/蜂窝切换、断网恢复）后通知内核立即重查账号线路，不等下一轮定时检查。
    private void scheduleNetworkChanged() {
        main.removeCallbacks(networkChanged);
        main.postDelayed(networkChanged, 1000);
    }

    private void notifyNetworkChanged() {
        if (!ready || !foreground) return;
        long generation = instanceGeneration.get();
        lifecycle.execute(() -> {
            try {
                if (generation == instanceGeneration.get()) request("account.networkChanged", new JSONObject());
            } catch (Exception ignored) { }
        });
    }

    public JSONObject state() { return state; }

    public boolean willRestore() { return preferences.getBoolean("start_on_launch", false); }

    public boolean signedIn() { return "loggedIn".equals(state.optString("phase")); }

    public void updateHostService(boolean running, int port, boolean udp) {
        hostServiceRunning = running;
        host = new HostEndpoint(port, udp);
        if (running && willRestore()) ensureStarted();
        refreshForeground();
        schedulePoll(0);
        if (!running && closeAfterHost) {
            lifecycle.execute(() -> main.post(() -> {
                if (closeAfterHost && !hostServiceRunning && visibleActivities == 0) stop();
            }));
        }
    }

    public void addListener(Listener listener) {
        listeners.add(listener);
        listener.changed(state, failure);
    }

    public void removeListener(Listener listener) { listeners.remove(listener); }

    public void ensureStarted() {
        if (starting || ready) return;
        starting = true;
        failure = "";
        long generation = instanceGeneration.get();
        commands.execute(() -> {
            String error = "";
            try {
                File directory = new File(app.getFilesDir(), "account");
                PackageInfo info = app.getPackageManager().getPackageInfo(app.getPackageName(), 0);
                String name = Build.MODEL == null ? "" : Build.MODEL.trim();
                name = name.replaceAll("[\\p{Cntrl}]", "");
                if (name.isEmpty()) name = "Android";
                if (name.codePointCount(0, name.length()) > 64) name = name.substring(0, name.offsetByCodePoints(0, 64));
                JSONObject metadata = new JSONObject().put("name", name).put("model", name).put("platform", "android")
                        .put("appVersion", info.versionName).put("osVersion", Build.VERSION.RELEASE)
                        .put("caps", new JSONArray().put("host").put("viewer").put("qdax1").put("scope-full1").put("public-nodes1"));
                String nativeID = DeviceRecordStore.storedViewerDeviceId(app);
                if (nativeID.matches("[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")) {
                    metadata.put("nativeDeviceID", nativeID);
                }
                request("account.start", new JSONObject()
                        .put("storageKey", new SecureCredentialStore(app).accountStorageKey())
                        .put("stateDir", directory.getAbsolutePath()).put("device", metadata)
                        .put("foreground", foreground));
                if (instanceGeneration.get() == generation) ready = true;
            } catch (Exception | LinkageError e) {
                error = visibleError(e, MobileStrings.get(R.string.acct_engine_start_failed));
            }
            String next = error;
            main.post(() -> {
                if (instanceGeneration.get() != generation) return;
                starting = false;
                failure = next;
                if (ready) {
                    syncForeground();
                    schedulePoll(0);
                }
                notifyListeners();
            });
        });
    }

    public void call(String operation, JSONObject params, Completion callback) {
        ensureStarted();
        commands.execute(() -> {
            JSONObject result = null;
            String error = "";
            try {
                if (!ready) throw new IllegalStateException(MobileStrings.get(R.string.acct_engine_not_ready));
                if (operation.startsWith("account.login.")) {
                    preferences.edit().putBoolean("start_on_launch", true).commit();
                }
                result = request(operation, params);
            } catch (Exception e) {
                error = visibleError(e, MobileStrings.get(R.string.acct_action_failed));
            }
            JSONObject reply = result;
            String message = error;
            main.post(() -> {
                if (callback != null) callback.finished(reply, message);
                if (ready) schedulePoll(0);
            });
        });
    }

    private JSONObject request(String operation, JSONObject params) throws Exception {
        long id = nextID.getAndIncrement();
        JSONObject input = new JSONObject().put("id", id).put("op", operation).put("params", params);
        JSONObject response = new JSONObject(NativeBridge.accountCommand(input.toString()));
        if (response.optLong("id", -1) != id) throw new IllegalStateException(MobileStrings.get(R.string.acct_response_invalid));
        JSONObject error = response.optJSONObject("error");
        if (error != null) throw new IllegalStateException(error.optString("message", MobileStrings.get(R.string.acct_action_failed)));
        JSONObject result = response.getJSONObject("result");
        if (operation.startsWith("directory.book.") && result.has("cacheFile")) {
            String name = result.getString("cacheFile");
            if (!name.matches("official-directory-[0-9a-f]{32}-[0-9a-f-]{36}\\.json")) {
                throw new IllegalStateException(MobileStrings.get(R.string.acct_book_cache_invalid));
            }
            File cache = new File(new File(app.getFilesDir(), "account"), name);
            try {
                JSONObject saved = new JSONObject(new String(java.nio.file.Files.readAllBytes(cache.toPath()), java.nio.charset.StandardCharsets.UTF_8));
                for (String field : new String[]{"cursor", "entries", "drafts"}) result.put(field, saved.get(field));
            } catch (Exception errorReadingCache) {
                throw new IllegalStateException(MobileStrings.get(R.string.acct_book_read_failed));
            }
        }
        return result;
    }

    private void pollState() {
        if (!ready) return;
        long previous = revision;
        long generation = instanceGeneration.get();
        lifecycle.execute(() -> {
            try {
                if (foreground) publishHost(generation);
                JSONObject params = new JSONObject();
                if (previous >= 0) params.put("since", previous);
                JSONObject next = request("account.state", params);
                if (!next.optBoolean("unchanged")) {
                    JSONObject server = next.optJSONObject("server");
                    if (server == null || server.optBoolean("pinned") || !OfficialAccount.isOrigin(server.optString("url"))) {
                        throw new IllegalStateException(MobileStrings.get(R.string.acct_response_invalid));
                    }
                }
                main.post(() -> {
                    if (!ready || instanceGeneration.get() != generation) return;
                    boolean changed = !next.optBoolean("unchanged") && next.optLong("rev", -1) > revision;
                    boolean recovered = !failure.isEmpty();
                    if (changed) {
                        state = next;
                        revision = next.optLong("rev");
                        exitReports.observe(next);
                        JSONObject server = next.optJSONObject("server");
                        if (!"loggingIn".equals(next.optString("phase"))) {
                            boolean configured = server != null && !server.optString("url").isEmpty();
                            if (preferences.getBoolean("start_on_launch", false) != configured)
                                preferences.edit().putBoolean("start_on_launch", configured).apply();
                        }
                    }
                    failure = "";
                    if (changed || recovered) notifyListeners();
                    // A temporary relay request can arrive while sharing in the background.
                    JSONObject server = state.optJSONObject("server");
                    JSONObject features = server == null ? null : server.optJSONObject("features");
                    boolean needsRelay = host.port() != 0 && features != null && features.optBoolean("clientRouteSwitch");
                    schedulePoll(foreground || needsRelay ? 1000 : 5000);
                });
            } catch (Exception e) {
                main.post(() -> {
                    if (instanceGeneration.get() != generation) return;
                    String previousError = failure;
                    failure = visibleError(e, MobileStrings.get(R.string.acct_state_failed));
                    if (!previousError.equals(failure)) notifyListeners();
                    schedulePoll(foreground ? 1000 : 5000);
                });
            }
        });
    }

    private void publishHost(long generation) throws Exception {
        HostEndpoint endpoint = host;
        boolean sharing = endpoint.port() != 0;
        ConnectivityManager manager = app.getSystemService(ConnectivityManager.class);
        Set<String> local = new LinkedHashSet<>();
        Set<String> prefixes = new LinkedHashSet<>();
        if (manager != null) for (Network network : manager.getAllNetworks()) {
            NetworkCapabilities caps = manager.getNetworkCapabilities(network);
            if (caps == null || !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                    || !(caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
                    || caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET))) continue;
            LinkProperties properties = manager.getLinkProperties(network);
            if (properties == null) continue;
            for (LinkAddress link : properties.getLinkAddresses()) {
                InetAddress address = link.getAddress();
                if (address.isAnyLocalAddress() || address.isLoopbackAddress() || address.isLinkLocalAddress()
                        || address.isMulticastAddress() || (sharing && !(address instanceof Inet4Address))) continue;
                String value = address.getHostAddress();
                if (value != null) {
                    int zone = value.indexOf('%');
                    String hostAddress = zone < 0 ? value : value.substring(0, zone);
                    if (local.add(hostAddress) && link.getPrefixLength() > 0) {
                        prefixes.add(hostAddress + "/" + link.getPrefixLength());
                    }
                    if (local.size() == 4) break;
                }
            }
            if (local.size() == 4) break;
        }
        JSONObject status = new JSONObject().put("sharing", sharing).put("port", endpoint.port())
                .put("udp", endpoint.udp()).put("lan", new JSONArray(local)).put("lanPrefixes", new JSONArray(prefixes));
        String serialized = status.toString();
        if (generation == hostGeneration && publishedHost.equals(serialized)) return;
        request("account.host.set", status);
        hostGeneration = generation;
        publishedHost = serialized;
    }

    private void schedulePoll(long delay) {
        main.removeCallbacks(poll);
        if (ready) main.postDelayed(poll, delay);
    }

    private void notifyListeners() {
        for (Listener listener : new ArrayList<>(listeners)) listener.changed(state, failure);
    }

    private void refreshForeground() {
        boolean value = visibleActivities > 0 || hostServiceRunning;
        if (foreground != value) {
            foreground = value;
            syncForeground();
            schedulePoll(0);
        }
    }

    private void syncForeground() {
        if (!ready) return;
        long generation = instanceGeneration.get();
        lifecycle.execute(() -> {
            try {
                if (generation != instanceGeneration.get()) return;
                boolean current = foreground;
                try {
                    if (!current) publishHost(generation);
                } finally {
                    request("account.setForeground", new JSONObject().put("foreground", current));
                }
            } catch (Exception e) {
                main.post(() -> {
                    failure = visibleError(e, MobileStrings.get(R.string.acct_route_state_failed));
                    notifyListeners();
                });
            }
        });
    }

    public void stop() {
        if (!ready && !starting) return;
        instanceGeneration.incrementAndGet();
        ready = false;
        starting = false;
        revision = -1;
        state = new JSONObject();
        exitReports.observe(state);
        failure = "";
        main.removeCallbacks(poll);
        notifyListeners();
        commands.execute(() -> {
            try { request("account.stop", new JSONObject()); }
            catch (Exception ignored) { }
        });
    }

    private static String visibleError(Throwable error, String fallback) {
        return error instanceof IllegalStateException && error.getMessage() != null ? error.getMessage() : fallback;
    }

    @Override public void onActivityStarted(Activity activity) {
        visibleActivities++;
        closeAfterHost = false;
        main.removeCallbacks(suspend);
        refreshForeground();
        if (willRestore()) ensureStarted();
    }
    @Override public void onActivityStopped(Activity activity) {
        if (--visibleActivities == 0) main.postDelayed(suspend, 200);
    }
    @Override public void onActivityCreated(Activity activity, Bundle state) {}
    @Override public void onActivityResumed(Activity activity) {
        schedulePoll(0);
    }
    @Override public void onActivityPaused(Activity activity) {}
    @Override public void onActivitySaveInstanceState(Activity activity, Bundle state) {}
    @Override public void onActivityDestroyed(Activity activity) {
        if (activity.isTaskRoot() && activity.isFinishing() && !activity.isChangingConfigurations()) {
            main.postDelayed(() -> {
                if (visibleActivities != 0) return;
                if (hostServiceRunning) closeAfterHost = true;
                else stop();
            }, 200);
        }
    }
}
