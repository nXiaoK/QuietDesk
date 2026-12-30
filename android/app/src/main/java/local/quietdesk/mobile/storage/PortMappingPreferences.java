package local.quietdesk.mobile.storage;

import android.content.Context;
import android.content.SharedPreferences;

/** TCP rules have their own store. Read only the old port rules on first use and never restart listeners. */
public final class PortMappingPreferences {
    static final String NAME = "quietdesk_port_mappings";
    static final String PREVIOUS_NAME = "quietdesk_tailnet_prefs";
    public static final String RULES = "port_mapping_rules_json";

    private PortMappingPreferences() {}

    public static synchronized SharedPreferences open(Context context) {
        var current = context.getSharedPreferences(NAME, Context.MODE_PRIVATE);
        if (!current.contains(RULES)) {
            var previous = context.getSharedPreferences(PREVIOUS_NAME, Context.MODE_PRIVATE);
            String rules;
            try { rules = previous.getString(RULES, "[]"); }
            catch (ClassCastException invalid) { rules = "[]"; }
            current.edit().putString(RULES, rules).apply();
        }
        return current;
    }
}
