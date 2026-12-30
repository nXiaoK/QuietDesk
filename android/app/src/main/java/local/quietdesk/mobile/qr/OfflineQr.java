package local.quietdesk.mobile.qr;

import android.graphics.Bitmap;
import android.graphics.Color;
import local.quietdesk.mobile.core.NativeBridge;
import org.json.JSONArray;
import org.json.JSONObject;

/** Local encoder with a four-module quiet zone and integer scaling. */
public final class OfflineQr {
    private OfflineQr() {}

    public static Bitmap render(String text, int targetPx) {
        if (text == null || text.isEmpty()) {
            return null;
        }
        try {
            JSONObject obj = new JSONObject(NativeBridge.encodeQr(text));
            if (!obj.optBoolean("ok", false)) {
                return null;
            }
            int size = obj.getInt("size");
            JSONArray rows = obj.getJSONArray("rows");
            if (size < 21 || size > 177 || rows.length() != size || targetPx < 1 || targetPx > 4096) return null;
            int quiet = 4;
            int total = size + quiet * 2;
            int scale = Math.max(4, targetPx / Math.max(1, total));
            int outDim = total * scale;
            int[] pixels = new int[outDim * outDim];
            java.util.Arrays.fill(pixels, Color.WHITE);
            for (int y = 0; y < size; y++) {
                String row = rows.getString(y);
                for (int x = 0; x < size && x < row.length(); x++) {
                    if (row.charAt(x) == '1') {
                        int startY = (y + quiet) * scale;
                        int startX = (x + quiet) * scale;
                        for (int dy = 0; dy < scale; dy++) {
                            int base = (startY + dy) * outDim + startX;
                            for (int dx = 0; dx < scale; dx++) {
                                pixels[base + dx] = Color.BLACK;
                            }
                        }
                    }
                }
            }
            return Bitmap.createBitmap(pixels, outDim, outDim, Bitmap.Config.ARGB_8888);
        } catch (Exception e) {
            return null;
        }
    }
}
