package local.quietdesk.mobile.update;

import android.content.SharedPreferences;
import java.io.IOException;
import java.net.CookieHandler;
import java.net.URL;
import java.security.SecureRandom;
import java.util.Base64;
import javax.net.ssl.HttpsURLConnection;
import local.quietdesk.mobile.MobileStrings;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.core.NativeBridge;
import org.json.JSONObject;

/** One local installation seed, separate signed histories for stable and beta. */
final class AndroidRollout {
    static final String BETA = "beta_opt_in";
    private static final String SEED = "rollout_seed";

    private AndroidRollout() {}

    static String channel(SharedPreferences prefs) {
        return prefs.getBoolean(BETA, false) ? "beta" : "stable";
    }

    record Selection(String channel, long sequence, long issuedAt, long expiresAt, boolean paused, UpdateTarget target) {
        String skippedVersionKey() {
            // Keep the pre-channel preference for stable clients.
            return "stable".equals(channel) ? "skipped_version" : channel + ".skipped_version";
        }

        boolean isActiveAt(long now) {
            return issuedAt <= now && now < expiresAt;
        }

        void requireCurrent(SharedPreferences prefs) {
            if (!channel.equals(AndroidRollout.channel(prefs))
                    || prefs.getLong(channel + ".sequence", 0) != sequence
                    || !isActiveAt(System.currentTimeMillis() / 1000)) {
                throw changed();
            }
        }
    }

    static SecurityException changed() {
        return new SecurityException(MobileStrings.get(R.string.updater_policy_changed));
    }

    // Do not alter the process-wide cookie handler. Refuse to share it with the
    // policy service, GitHub or any redirect target.
    static HttpsURLConnection openAnonymous(URL url) throws IOException {
        if (CookieHandler.getDefault() != null) return null;
        HttpsURLConnection conn = (HttpsURLConnection) url.openConnection();
        conn.setInstanceFollowRedirects(false);
        conn.setConnectTimeout(12_000);
        conn.setReadTimeout(25_000);
        conn.setUseCaches(false);
        if (CookieHandler.getDefault() != null) {
            conn.disconnect();
            return null;
        }
        return conn;
    }

    private static String fetch(String channel) {
        try {
            URL url = new URL("https://desk.xiaok.eu.org/api/v1/updates/" + channel + "/android.json");
            HttpsURLConnection conn = openAnonymous(url);
            if (conn == null) return null;
            try {
                if (conn.getResponseCode() != 200) return null;
                return Base64.getEncoder().encodeToString(AndroidUpdater.readEnvelope(conn));
            } finally {
                conn.disconnect();
            }
        } catch (Exception ignored) {
            // Native verification must still accept the cached policy at the current time.
            return null;
        }
    }

    static Selection refresh(SharedPreferences prefs, String[] installed) throws Exception {
        if (installed[0].isEmpty() || Long.parseLong(installed[1]) <= 0) throw changed();
        String channel = channel(prefs);
        String fresh = fetch(channel);
        synchronized (AndroidRollout.class) {
            if (!channel.equals(channel(prefs))) throw changed();
            String seed = prefs.getString(SEED, null);
            if (seed == null) {
                if (prefs.contains("beta.sequence") || prefs.contains("stable.sequence")) throw changed();
                byte[] random = new byte[32];
                new SecureRandom().nextBytes(random);
                seed = Base64.getEncoder().encodeToString(random);
            }
            String prefix = channel + ".";
            JSONObject input = new JSONObject()
                    .put("channel", channel)
                    .put("currentVersion", installed[0])
                    .put("currentBuild", Long.parseLong(installed[1]))
                    .put("seed", seed)
                    .put("sequence", prefs.getLong(prefix + "sequence", 0))
                    .put("payloadSHA256", prefs.getString(prefix + "payloadSHA256", ""))
                    .put("cached", prefs.getString(prefix + "envelope", null))
                    .put("fresh", fresh);
            JSONObject result = new JSONObject(NativeBridge.selectAndroidUpdate(input.toString()));
            if (!result.getBoolean("ok")) {
                throw new SecurityException(MobileStrings.get(R.string.updater_policy_unavailable));
            }
            long sequence = result.getLong("sequence");
            if (!result.getBoolean("cached") && !prefs.edit()
                    .putString(SEED, seed)
                    .putLong(prefix + "sequence", sequence)
                    .putString(prefix + "payloadSHA256", result.getString("payloadSHA256"))
                    .putString(prefix + "envelope", fresh)
                    .commit()) {
                throw new IllegalStateException(MobileStrings.get(R.string.updater_policy_unavailable));
            }
            JSONObject entry = result.optJSONObject("target");
            UpdateTarget target = entry == null ? null : new UpdateTarget(
                    entry.getString("version"), entry.getLong("build"), entry.getString("manifestSHA256"));
            return new Selection(channel, sequence, result.getLong("issuedAt"), result.getLong("expiresAt"),
                    result.getBoolean("paused"), target);
        }
    }

    static Selection recheck(SharedPreferences prefs, String[] installed, Selection prior) throws Exception {
        if (!prior.channel.equals(channel(prefs))) throw changed();
        Selection current = refresh(prefs, installed);
        if (!prior.channel.equals(current.channel) || prior.target == null || !prior.target.equals(current.target)) {
            throw changed();
        }
        return current;
    }
}
