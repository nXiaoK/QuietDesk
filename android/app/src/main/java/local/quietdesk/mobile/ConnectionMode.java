package local.quietdesk.mobile;

import android.content.Intent;
import local.quietdesk.mobile.session.SessionActivity;

/** Per-connection intent. No row or quick action changes the next connection. */
public enum ConnectionMode {
    DESKTOP, VIEW, APPLICATIONS, FILES;

    public Intent apply(Intent intent) {
        return intent.putExtra("viewOnly", this == VIEW || this == FILES)
                .putExtra(SessionActivity.EXTRA_APPLICATION_ONLY, this == APPLICATIONS)
                .putExtra("openFiles", this == FILES);
    }
}
