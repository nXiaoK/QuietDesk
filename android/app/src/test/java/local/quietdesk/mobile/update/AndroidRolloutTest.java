package local.quietdesk.mobile.update;

import java.net.CookieHandler;
import java.net.CookieManager;
import java.net.URL;
import java.net.URLConnection;
import java.net.URLStreamHandler;
import java.util.HashMap;

/** JVM-only selection checks, without installing the app or accessing user preferences. */
public final class AndroidRolloutTest {
    public static void main(String[] args) throws Exception {
        CookieHandler previous = CookieHandler.getDefault();
        CookieManager cookies = new CookieManager();
        try {
            CookieHandler.setDefault(cookies);
            URL url = new URL(null, "https://example.invalid/", new URLStreamHandler() {
                @Override protected URLConnection openConnection(URL ignored) {
                    throw new AssertionError("Opened an update connection with shared cookies");
                }
            });
            if (AndroidRollout.openAnonymous(url) != null || CookieHandler.getDefault() != cookies) {
                throw new AssertionError("Shared cookie handler changed");
            }
        } finally {
            CookieHandler.setDefault(previous);
        }
        System.out.println("PASS Android shared cookie handler refused before opening a connection");
        var stable = new AndroidRollout.Selection("stable", 1, 100, 200, false, null);
        var beta = new AndroidRollout.Selection("beta", 1, 100, 200, false, null);
        if (!stable.isActiveAt(100) || !stable.isActiveAt(199) || stable.isActiveAt(99) || stable.isActiveAt(200)) {
            throw new AssertionError("Clock rollback or expiry not handled");
        }
        System.out.println("PASS Android policy validity checked at both time boundaries");
        var prefs = new HashMap<String, String>();
        prefs.put("skipped_version", "0.8.6");
        if (!"0.8.6".equals(prefs.get(stable.skippedVersionKey())) || prefs.containsKey(beta.skippedVersionKey())) {
            throw new AssertionError("The legacy skip must only apply to stable");
        }
        prefs.put(beta.skippedVersionKey(), "0.8.7");
        if (!"0.8.6".equals(prefs.get(stable.skippedVersionKey()))) throw new AssertionError("Beta changed stable skip");
        System.out.println("PASS Android stable/beta skip isolation and legacy stable key");
    }
}
