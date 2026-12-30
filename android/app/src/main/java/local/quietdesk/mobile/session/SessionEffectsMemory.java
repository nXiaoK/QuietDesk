package local.quietdesk.mobile.session;

import android.content.Context;
import android.content.SharedPreferences;

/**
 * The effects the user switched on for one controlled device, requested again on its next connection.
 * Switching one off is remembered at once; switching one on is remembered as the host applied it,
 * so a failed attempt is not repeated.
 */
final class SessionEffectsMemory {
    static final int MUTED = 1, PRIVACY = 2, LOCK = 4, DIM = 8;

    private final SharedPreferences preferences;
    private final String key;
    private int remembered;
    private int pending;

    SessionEffectsMemory(Context context, String device) {
        preferences = context.getApplicationContext().getSharedPreferences("quietdesk_session_effects", Context.MODE_PRIVATE);
        key = "effects_" + device;
        remembered = preferences.getInt(key, 0) & (MUTED | PRIVACY | LOCK | DIM);
    }

    static int flags(boolean muted, boolean privacy, boolean lock, boolean dim) {
        return (muted ? MUTED : 0) | (privacy ? PRIVACY : 0) | (lock ? LOCK : 0) | (dim ? DIM : 0);
    }

    /** The effects a new connection asks for; zero when nothing is remembered. */
    int connectionState() { return remembered; }

    /** Records a user toggle that changes {@code current} into {@code next}. */
    void requested(int current, int next) {
        pending = next & ~current;
        store(remembered & ~(current & ~next));
    }

    /** Applies the host's reported state to the effects the user just switched on. */
    void confirmed(int state) {
        store((remembered & ~pending) | (state & pending));
        pending = 0;
    }

    private void store(int next) {
        if (next == remembered) return;
        remembered = next;
        if (next == 0) preferences.edit().remove(key).apply();
        else preferences.edit().putInt(key, next).apply();
    }
}
