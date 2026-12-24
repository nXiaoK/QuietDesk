package local.quietdesk.mobile.session;

import android.content.Context;
import local.quietdesk.mobile.R;

/** The control connection, UDP peer selection and committed video path change independently. */
public final class SessionMediaRoute {
    public enum Control { direct, relay, tailnet }
    public enum Media {
        negotiating, directCompatibleTCP, relayCompatibleTCP, tailnetCompatibleTCP,
        directTCP, relayTCP, tailnetTCP, directUDP, relayUDP, tailnetUDP, punchedUDP
    }

    private enum Video { UNKNOWN, UDP, TCP, SHARED }
    private final Context context;
    private Control control;
    private String baseline = "";
    private String peer = "";
    private Video video = Video.UNKNOWN;

    SessionMediaRoute(Context context) {
        this.context = context;
    }

    void reset() {
        control = null;
        baseline = "";
        peer = "";
        video = Video.UNKNOWN;
    }

    void account(String route, String label) {
        switch (route) {
            case "relay" -> select(Control.relay, label.isEmpty() ? context.getString(R.string.session_route_platform) : label);
            case "direct" -> select(Control.direct, label.isEmpty() ? context.getString(R.string.session_route_direct) : label);
            case "tailnet" -> select(Control.tailnet, label.isEmpty() ? context.getString(R.string.session_route_tailnet) : label);
        }
    }

    void manual(String state, boolean tailnet) {
        if (tailnet) {
            String name = state.startsWith("headscale") ? "Headscale" : "Tailscale";
            String mode = state.substring(Math.min(name.length(), state.length()));
            if (mode.equals("Direct")) name += " · " + context.getString(R.string.session_route_p2p);
            else if (mode.startsWith("Derp")) name += " · " + context.getString(R.string.session_route_derp);
            select(Control.tailnet, name);
            return;
        }
        switch (state) {
            case "relay" -> select(Control.relay, context.getString(R.string.session_route_relay));
            case "relayProxy" -> select(Control.relay, context.getString(R.string.session_route_relay_proxy));
            case "direct" -> select(Control.direct, context.getString(R.string.session_route_direct));
            case "directProxy" -> select(Control.direct, context.getString(R.string.session_route_direct_proxy));
        }
    }

    private void select(Control route, String label) {
        control = route;
        baseline = label;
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
        if (control == null) return context.getString(R.string.session_route_connecting);
        if (applicationOnly) return baseline;
        return switch (media()) {
            case negotiating -> baseline + " · " + context.getString(R.string.session_route_negotiating);
            case punchedUDP -> context.getString(R.string.session_route_punched);
            case relayUDP -> baseline + " · UDP" + switch (peer) {
                case "checking" -> " · " + context.getString(R.string.session_route_checking);
                case "relayFaster" -> " · " + context.getString(R.string.session_route_faster);
                case "unreachable" -> " · " + context.getString(R.string.session_route_unreachable);
                default -> "";
            };
            case directUDP, tailnetUDP -> baseline + " · UDP";
            case directTCP, tailnetTCP, relayTCP -> baseline + " · TCP";
            case directCompatibleTCP, tailnetCompatibleTCP, relayCompatibleTCP ->
                    baseline + " · " + context.getString(R.string.session_route_compatible);
        };
    }
}
