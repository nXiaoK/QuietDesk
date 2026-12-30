package local.quietdesk.mobile.account;

import android.app.Application;
import local.quietdesk.mobile.MobileStrings;
import local.quietdesk.mobile.storage.OutboundProxySettings;

public final class AccountApplication extends Application {
    @Override public void onCreate() {
        super.onCreate();
        MobileStrings.install(this);
        OutboundProxySettings.install(this);
        AccountManager.get(this);
    }

    @Override public void onTerminate() {
        AccountManager.get(this).stop();
        super.onTerminate();
    }
}
