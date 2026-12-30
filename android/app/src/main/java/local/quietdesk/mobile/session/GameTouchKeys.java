package local.quietdesk.mobile.session;

import java.util.Arrays;
import java.util.HashSet;
import java.util.Locale;
import java.util.Set;

/** Ordered bindings for up, left, down, right, turn left and turn right. */
final class GameTouchKeys {
    static final String DEFAULT = "W A S D LEFT RIGHT";

    static String[] parse(String text) {
        if (text.length() > 64) return null;
        String[] keys = text.trim().toUpperCase(Locale.ROOT).split("\\s+");
        Set<String> unique = new HashSet<>(Arrays.asList(keys));
        if (keys.length != 6 || unique.size() != keys.length) return null;
        for (String key : keys) {
            if (!available(key)) return null;
        }
        return keys;
    }

    /** A tap edits a draft only. Swapping makes duplicate assignments impossible. */
    static final class Draft {
        private final String initial;
        private String[] keys;
        int role;
        int category;
        boolean importing;
        String text = "";

        Draft(String[] saved) {
            initial = String.join(" ", saved);
            keys = parse(initial);
            if (keys == null) throw new IllegalArgumentException("invalid bindings");
        }

        String key(int index) { return keys[index]; }
        String value() { return String.join(" ", keys); }
        boolean modified() { return !initial.equals(value()); }
        int owner(String key) { return Arrays.asList(keys).indexOf(key); }

        int assign(String key) {
            if (!available(key)) throw new IllegalArgumentException("unsupported key");
            int index = owner(key);
            if (index >= 0) keys[index] = keys[role];
            keys[role] = key;
            return index;
        }

        boolean replace(String raw) {
            String[] parsed = parse(raw);
            if (parsed == null) return false;
            keys = parsed;
            return true;
        }
    }

    private static boolean available(String key) {
        return key != null && key.matches("[A-Z0-9]|UP|LEFT|DOWN|RIGHT|SPACE");
    }
}
