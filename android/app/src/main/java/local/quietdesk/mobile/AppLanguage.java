package local.quietdesk.mobile;

import android.app.LocaleManager;
import android.content.Context;
import android.content.res.Configuration;
import android.os.Build;
import android.os.LocaleList;

public final class AppLanguage {
    private static final String PREFERENCES = "app_language";

    private AppLanguage() {}

    public static String choice(Context context) {
        if (Build.VERSION.SDK_INT >= 33) {
            return context.getSystemService(LocaleManager.class).getApplicationLocales().toLanguageTags();
        }
        return context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE).getString("tag", "");
    }

    static void set(Context context, String tag) {
        if (Build.VERSION.SDK_INT >= 33) {
            context.getSystemService(LocaleManager.class).setApplicationLocales(LocaleList.forLanguageTags(tag));
        } else {
            context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE).edit().putString("tag", tag).apply();
        }
    }

    public static Context wrap(Context base) {
        return wrap(base, new Configuration());
    }

    /** Scope night resources to this viewer, including nested native dialogs.
     * Leave orientation, density and other configuration changes to Android. */
    public static Context wrapViewer(Context base) {
        Configuration viewer = new Configuration();
        viewer.uiMode = Configuration.UI_MODE_NIGHT_YES;
        return wrap(base, viewer);
    }

    private static Context wrap(Context base, Configuration configuration) {
        String tag = Build.VERSION.SDK_INT >= 33 ? "" : choice(base);
        if (!tag.isEmpty()) configuration.setLocales(LocaleList.forLanguageTags(tag));
        else if (configuration.uiMode == 0) return base;
        return base.createConfigurationContext(configuration);
    }
}
