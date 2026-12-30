package local.quietdesk.mobile;

import android.app.Activity;
import android.app.AlertDialog;
import android.widget.Button;
import java.util.function.BiConsumer;
import org.json.JSONObject;

/** One dialog per route. The second step reuses the same window. */
public final class TrafficConfirmation {
    private TrafficConfirmation() {}

    public static AlertDialog ask(Activity activity, JSONObject quote, BiConsumer<Boolean, Boolean> decision) {
        var grant = quote == null ? null : quote.optJSONObject("grant");
        if (activity.isFinishing() || activity.isDestroyed() || grant == null || quote.optLong("threshold", 0) <= 0) {
            decision.accept(false, false);
            return null;
        }
        boolean port = "port".equals(grant.optString("purpose"));
        int title = quote.optBoolean("desktopFile") ? R.string.traffic_confirm_transfer
                : port ? R.string.traffic_confirm_port : R.string.traffic_confirm_files;
        long bytes = counter(grant, "estimate");
        String estimate = bytes < 0 ? activity.getString(R.string.traffic_confirm_unknown)
                : bytes == 0 && !quote.optBoolean("desktopFile")
                ? activity.getString(R.string.traffic_confirm_browse) : TrafficVolume.text(bytes);
        String balance = TrafficVolume.text(counter(quote, "available"));
        String remaining = counter(quote, "platformDaily") == 0 ? activity.getString(R.string.hub_unlimited)
                : TrafficVolume.text(counter(quote, "platformRemaining"));
        String route = activity.getString(grant.optBoolean("platform")
                ? R.string.hub_platform_quota : R.string.hub_mutual_quota);
        String message = activity.getString(R.string.traffic_confirm_message, route, balance, remaining, estimate);
        long limit = quote.optLong("threshold");
        boolean second = bytes < 0 || bytes > limit || quote.optBoolean("second");
        AlertDialog dialog = new MobileUi(activity).alert().setTitle(title).setMessage(message)
                .setPositiveButton(R.string.acct_next, null)
                .setNegativeButton(android.R.string.cancel, (d, which) -> decision.accept(false, false))
                .setOnCancelListener(d -> decision.accept(false, false)).create();
        dialog.setOnShowListener(d -> {
            Button next = dialog.getButton(AlertDialog.BUTTON_POSITIVE);
            next.setOnClickListener(v -> {
                if (second) {
                    dialog.setTitle(R.string.traffic_confirm_large);
                    dialog.setMessage(message + "\n\n" + activity.getString(R.string.traffic_confirm_limit, TrafficVolume.text(limit)));
                    next.setText(R.string.traffic_confirm_accept);
                    next.setOnClickListener(confirm -> {
                        dialog.dismiss();
                        decision.accept(true, true);
                    });
                } else {
                    dialog.dismiss();
                    decision.accept(true, false);
                }
            });
        });
        dialog.show();
        return dialog;
    }

    private static long counter(JSONObject data, String field) {
        try { return Long.parseLong(data.optString(field)); }
        catch (NumberFormatException invalid) { return -1; }
    }
}
