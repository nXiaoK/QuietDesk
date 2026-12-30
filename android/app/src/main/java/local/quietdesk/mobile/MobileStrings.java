package local.quietdesk.mobile;

import android.app.Application;
import android.content.Context;
import android.content.res.Configuration;
import java.util.Locale;

/** Resource access for background workers that do not hold an Activity. */
public final class MobileStrings {
    private static volatile Application application;

    private MobileStrings() {}

    public static void install(Application app) {
        application = app;
    }

    public static String get(int id, Object... args) {
        Context context = AppLanguage.wrap(application);
        return args.length == 0 ? context.getString(id) : context.getString(id, args);
    }

    /** Only for recognizing fixed text emitted by older peers. */
    public static String legacyChinese(int id) {
        Configuration config = new Configuration();
        config.setLocale(Locale.SIMPLIFIED_CHINESE);
        return application.createConfigurationContext(config).getString(id);
    }
}
