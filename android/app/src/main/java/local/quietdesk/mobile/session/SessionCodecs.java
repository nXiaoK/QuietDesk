package local.quietdesk.mobile.session;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import org.json.JSONArray;
import org.json.JSONObject;

/** From the viewer core, after intersecting host support with actual local probes. */
record SessionCodecs(List<Limit> choices, String selected, String applied, boolean pending, boolean extended) {
    record Limit(String codec, int edge, int fps, int mbps) {}

    static SessionCodecs parse(JSONObject menu) {
        JSONArray rows = menu == null ? null : menu.optJSONArray("choices");
        if (rows == null || rows.length() < 1 || rows.length() > 3) return null;
        var ids = new HashSet<String>();
        List<Limit> choices = new ArrayList<>();
        for (int i = 0; i < rows.length(); i++) {
            JSONObject row = rows.optJSONObject(i);
            JSONObject maximum = row == null ? null : row.optJSONObject("maximum");
            if (maximum == null) return null;
            String id = row.optString("codec");
            int edge = maximum.optInt("longestEdge"), fps = maximum.optInt("framesPerSecond"), rate = maximum.optInt("megabits");
            if (!valid(id) || !ids.add(id) || edge < 1 || edge > 8192 || fps < 10 || fps > 240 || rate < 1 || rate > 100) return null;
            choices.add(new Limit(id, edge, fps, rate));
        }
        String applied = menu.optString("applied");
        String selected = menu.isNull("selected") ? "auto" : menu.optString("selected");
        boolean pending = menu.optBoolean("pending");
        if (!valid(applied) || (!"auto".equals(selected) && (!valid(selected) || !pending && !ids.contains(selected)))) return null;
        return new SessionCodecs(java.util.Collections.unmodifiableList(choices), selected, applied, pending, menu.optBoolean("extended"));
    }

    private static boolean valid(String id) { return id.equals("h264") || id.equals("hevc") || id.equals("av1"); }

    boolean selectable(String id) {
        if (pending || id.equals(selected)) return false;
        if ("auto".equals(id)) return true;
        for (Limit item : choices) if (item.codec().equals(id)) return true;
        return false;
    }

    Limit current() {
        for (Limit item : choices) if (item.codec().equals(applied)) return item;
        return null;
    }

    static String label(String id) {
        return switch (id) {
            case "h264" -> "H.264";
            case "hevc" -> "HEVC";
            case "av1" -> "AV1";
            default -> "—";
        };
    }
}
