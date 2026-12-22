package local.quietdesk.mobile.session;

/** The control connection, UDP peer selection and committed video path change independently. */
public final class SessionMediaRoute {
    public enum Control { direct, relay, tailnet }
    public enum Media {
        negotiating, directCompatibleTCP, relayCompatibleTCP, tailnetCompatibleTCP,
        directTCP, relayTCP, tailnetTCP, directUDP, relayUDP, tailnetUDP, punchedUDP
    }

    private enum Video { UNKNOWN, UDP, TCP, SHARED }
    private Control control;
    private String baseline = "";
    private String peer = "";
    private Video video = Video.UNKNOWN;

    void reset() {
        control = null;
        baseline = "";
        peer = "";
        video = Video.UNKNOWN;
    }

    void account(String route, String label) {
        switch (route) {
            case "relay" -> select(Control.relay, label, "平台中继");
            case "direct" -> select(Control.direct, label, "直连");
            case "tailnet" -> select(Control.tailnet, label, "虚拟组网");
        }
    }

    void manual(String state, boolean tailnet) {
        if (tailnet) {
            String name = state.startsWith("headscale") ? "Headscale" : "Tailscale";
            String mode = state.substring(Math.min(name.length(), state.length()));
            if (mode.equals("Direct")) name += " · P2P 直连";
            else if (mode.startsWith("Derp")) name += " · DERP 中继";
            select(Control.tailnet, name, "");
            return;
        }
        switch (state) {
            case "relay" -> select(Control.relay, "自建中继", "");
            case "relayProxy" -> select(Control.relay, "自建中继 · 出站代理 · 代理端 DNS", "");
            case "direct" -> select(Control.direct, "直连", "");
            case "directProxy" -> select(Control.direct, "设备直连 · 出站代理 · 代理端 DNS", "");
        }
    }

    private void select(Control route, String label, String fallback) {
        control = route;
        baseline = label.isEmpty() ? fallback : label;
        peer = "";
    }

    void peer(String state) {
        if (control != Control.relay) return;
        peer = switch (state) {
            case "directHost", "directSrflx", "directPrflx", "checking", "relayFaster", "unreachable" -> state;
            default -> "";
        };
    }

    // Only phase 2 commits a path. Probes and switches that later abort must not change the label.
    boolean observe(int phase, int path) {
        if (phase != 2) return false;
        Video next = switch (path) {
            case 1 -> Video.UDP;
            case 2 -> Video.TCP;
            case 3 -> Video.SHARED;
            default -> video;
        };
        if (video == next) return false;
        video = next;
        return true;
    }

    void legacyFrame() {
        if (video == Video.UNKNOWN) video = Video.SHARED;
    }

    public Control control() { return control; }

    public Media media() {
        if (control == null || video == Video.UNKNOWN) return Media.negotiating;
        return switch (control) {
            case direct -> video == Video.UDP ? Media.directUDP :
                    video == Video.TCP ? Media.directTCP : Media.directCompatibleTCP;
            case relay -> video == Video.UDP ? (peer.startsWith("direct") ? Media.punchedUDP : Media.relayUDP) :
                    video == Video.TCP ? Media.relayTCP : Media.relayCompatibleTCP;
            case tailnet -> video == Video.UDP ? Media.tailnetUDP :
                    video == Video.TCP ? Media.tailnetTCP : Media.tailnetCompatibleTCP;
        };
    }

    String label(boolean applicationOnly) {
        if (control == null) return "正在连接";
        if (applicationOnly) return baseline;
        return switch (media()) {
            case negotiating -> baseline + " · 视频协商中";
            case punchedUDP -> "打洞直连 · P2P UDP";
            case relayUDP -> baseline + " · UDP" + switch (peer) {
                case "checking" -> " · 正在打洞";
                case "relayFaster" -> " · 中继更优";
                case "unreachable" -> " · 直连暂不可用";
                default -> "";
            };
            case directUDP, tailnetUDP -> baseline + " · UDP";
            case directTCP, tailnetTCP, relayTCP -> baseline + " · TCP";
            case directCompatibleTCP, tailnetCompatibleTCP, relayCompatibleTCP -> baseline + " · TCP 兼容模式";
        };
    }
}
