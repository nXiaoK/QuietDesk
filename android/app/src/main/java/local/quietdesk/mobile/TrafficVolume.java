package local.quietdesk.mobile;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.util.Locale;

/** Account counters are decimal strings. Keep them integral, even above 2^53. */
public final class TrafficVolume {
    private static final long MB = 1L << 20, GB = 1L << 30;
    private TrafficVolume() {}

    public static String text(String raw) {
        try { return text(Long.parseLong(raw)); }
        catch (NumberFormatException invalid) { return "—"; }
    }

    public static String text(long bytes) {
        if (bytes < 0) return "—";
        long unit = bytes >= GB ? GB : MB;
        BigDecimal rounded = BigDecimal.valueOf(bytes).divide(BigDecimal.valueOf(unit), 2, RoundingMode.HALF_UP);
        if (bytes > 0 && rounded.signum() == 0) return "<0.01 MB";
        return rounded.stripTrailingZeros().toPlainString() + (unit == GB ? " GB" : " MB");
    }

    public record Amount(String value, boolean gb) {}

    public static Amount edit(long bytes) {
        boolean gb = bytes % GB == 0;
        String value = BigDecimal.valueOf(bytes).divide(BigDecimal.valueOf(gb ? GB : MB), 6,
                RoundingMode.HALF_UP).stripTrailingZeros().toPlainString();
        return new Amount(value, gb);
    }

    public static long threshold(String input, boolean gb) {
        String normalized = input.trim().replace(',', '.');
        if (!normalized.matches("[0-9]{1,7}(?:\\.[0-9]{1,6})?")) return -1;
        long bytes = new BigDecimal(normalized).multiply(BigDecimal.valueOf(gb ? GB : MB))
                .setScale(0, RoundingMode.HALF_UP).longValueExact();
        return bytes > 0 && bytes <= (1L << 40) ? bytes : -1;
    }

    public static String percent(int permille) {
        return permille < 0 || permille > 1000 ? "—" : String.format(Locale.ROOT, "%.1f%%", permille / 10.0);
    }
}
