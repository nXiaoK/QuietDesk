package local.quietdesk.mobile.session;

import android.content.Context;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.TrafficVolume;
import org.json.JSONObject;

/** Receipt-backed counts for the current tunnel. A missing estimate is not a zero balance. */
record SessionMeter(boolean platform, long used, long reserved, Long remaining, boolean last) {
    static SessionMeter parse(JSONObject sample) {
        if (sample == null || !(sample.opt("platform") instanceof Boolean platform)
                || !(sample.opt("lastBudget") instanceof Boolean last)) return null;
        try {
            long used = bytes(sample.opt("used")), reserved = bytes(sample.opt("reserved"));
            Long remaining = sample.isNull("remaining") ? null : bytes(sample.opt("remaining"));
            if (remaining != null && remaining < reserved) return null;
            return new SessionMeter(platform, used, reserved, remaining, last);
        } catch (NumberFormatException invalid) { return null; }
    }

    private static long bytes(Object raw) {
        if (!(raw instanceof String s) || !s.matches("[0-9]{1,19}")) throw new NumberFormatException();
        return Long.parseLong(s);
    }

    String summary(Context context) {
        String title = context.getString(platform ? R.string.op_meter_platform : R.string.op_meter_mutual);
        String usage = context.getString(R.string.op_meter_used, TrafficVolume.text(used));
        String left = remaining == null ? "" : " · " + context.getString(R.string.op_meter_remaining, TrafficVolume.text(remaining));
        return (last ? context.getString(R.string.op_meter_low) + " · " : "") + title + " · " + usage + left;
    }

    String detail(Context context) {
        return summary(context) + "\n" + context.getString(remaining == null ? R.string.op_meter_single : R.string.op_meter_reserved,
                TrafficVolume.text(reserved)) + "\n" + context.getString(R.string.op_meter_note);
    }
}
