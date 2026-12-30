package local.quietdesk.mobile.session;

import android.content.res.ColorStateList;
import android.view.Gravity;
import android.widget.LinearLayout;
import android.widget.RadioButton;
import android.widget.SeekBar;
import android.widget.TextView;
import java.util.ArrayList;
import java.util.List;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.session.SessionOperations.OperationsPage;

/** Controls reflect the current stream. Requests never write the applied values. */
final class SessionQuality {
    private record Preset(int name, int rate, String id) {}
    private static final Preset[] PRESETS = {
            new Preset(R.string.op_quality_smooth, 4, "android.smooth"),
            new Preset(R.string.op_quality_hd, 8, "android.hd"),
            new Preset(R.string.op_quality_ultra, 15, "android.ultraHD"),
            new Preset(R.string.op_quality_original, 30, "android.original")
    };

    private final SessionActivity host;
    private final SessionState peer;
    private boolean custom;

    SessionQuality(SessionActivity host) {
        this.host = host;
        peer = host.peer;
    }

    private String t(int id) { return host.getString(id); }
    private SessionPalette.Sheet colors() { return SessionPalette.sheet(host); }

    void opened() {
        custom = true;
        for (Preset item : presets()) if (item.rate == peer.appliedMbps) custom = false;
    }

    private SessionCodecs.Limit limit() { return peer.codecs == null ? null : peer.codecs.current(); }

    private List<Preset> presets() {
        var result = new ArrayList<Preset>();
        for (Preset item : PRESETS) {
            if (limit() != null && item.rate > limit().mbps()) continue;
            if (peer.codecs != null && !peer.codecs.extended() && item.rate != 8) continue;
            result.add(item);
        }
        return result;
    }

    void display() {
        if (!peer.connected || !peer.allows("view")) { host.panel.addSection(t(R.string.op_quality_denied)); return; }
        if (peer.supportsLiveSettings) {
            host.panel.addSection(t(R.string.op_quality_status));
            LinearLayout live = SessionWidgets.card(host);
            String details = peer.videoWidth + " × " + peer.videoHeight + " · " + peer.appliedFps + " fps · " + peer.appliedMbps + " Mbps";
            SessionWidgets.addRow(live, SessionWidgets.row(host, 0, details, null, false, null));
            host.panel.addBlock(live);
            if (peer.codecs != null) codecs(peer.codecs);
            host.panel.addSection(t(R.string.op_rate));
            frameRate();
            bitrate();
            host.panel.addBlock(SessionWidgets.text(host, host.getString(R.string.op_estimate,
                    Math.round(peer.appliedMbps * 60.0 / 8 / 1.048576)), 14, colors().detail(), false));
        }
        displays();
    }

    private void codecs(SessionCodecs options) {
        int decoder = peer.pictureReady && host.engine.decoder != null ? host.engine.decoder.currentCodec() : -1;
        String name = switch (decoder) { case 0 -> "H.264"; case 1 -> "HEVC"; case 2 -> "AV1"; default -> ""; };
        host.panel.addSection(name.isEmpty() ? t(R.string.op_codec) : host.getString(R.string.op_codec_now, name));
        LinearLayout formats = SessionWidgets.card(host);
        codec(formats, options, "auto", t(R.string.op_codec_auto));
        for (var item : options.choices()) {
            String label = SessionCodecs.label(item.codec()) + " · " + host.getString(R.string.op_limit, item.fps(), item.mbps());
            codec(formats, options, item.codec(), label);
        }
        host.panel.addBlock(formats);
        host.panel.addBlock(SessionWidgets.text(host, t(options.pending() ? R.string.op_codec_await : R.string.op_codec_hint),
                13, colors().detail(), false));
    }

    private void codec(LinearLayout card, SessionCodecs menu, String id, String label) {
        LinearLayout row = radio(label, id.equals(menu.selected()), () -> {
            if (host.panel.operationsPage != OperationsPage.DISPLAY) return;
            if (!host.engine.selectCodec(menu, id))
                host.scene.showTransientMessage(t(R.string.op_codec_failed), SessionPalette.LABEL, 3000);
        });
        row.setTag("codec-" + id);
        row.setEnabled(menu.selectable(id));
        if (menu.pending()) row.setAlpha(.6f);
        SessionWidgets.addRow(card, row);
    }

    private void frameRate() {
        int ceiling = limit() == null ? 60 : limit().fps();
        List<Integer> values = new ArrayList<>();
        for (int value : new int[]{15, 30, 60, 120}) if (value <= ceiling) values.add(value);
        if (!values.contains(ceiling)) values.add(ceiling);
        if (!values.contains((int) peer.appliedFps) && peer.appliedFps >= 10 && peer.appliedFps <= ceiling)
            values.add((int) peer.appliedFps);
        java.util.Collections.sort(values);
        LinearLayout frames = SessionWidgets.card(host);
        var labels = values.stream().map(String::valueOf).toArray(String[]::new);
        frames.addView(SessionWidgets.row(host, 0, t(R.string.op_quality_frame), peer.appliedFps + " fps", false, null));
        frames.addView(SessionWidgets.segments(host, labels, values.indexOf((int) peer.appliedFps),
                index -> host.engine.sendQuality(peer.appliedLongestEdge, values.get(index), peer.appliedMbps)), inset(50));
        host.panel.addBlock(frames);
    }

    private void bitrate() {
        var choices = presets();
        LinearLayout card = SessionWidgets.card(host);
        if (!choices.isEmpty()) {
            card.addView(SessionWidgets.segments(host, new String[]{t(R.string.op_presets), t(R.string.op_custom)}, custom ? 1 : 0, index -> {
                custom = index == 1;
                host.panel.refreshOperationsPage(true);
            }), inset(54));
        }
        if (custom || choices.isEmpty()) {
            int ceiling = limit() == null ? 60 : limit().mbps();
            int[] all = peer.codecs != null && !peer.codecs.extended() ? new int[]{1,2,3,5,8,12} :
                    new int[]{1,2,3,4,5,6,8,10,12,15,20,25,30,40,50,60,80,100};
            int[] rates = java.util.Arrays.stream(all).filter(v -> v <= ceiling).toArray();
            LinearLayout row = new LinearLayout(host);
            row.setGravity(Gravity.CENTER_VERTICAL);
            row.setPadding(host.dp(10), 0, host.dp(10), 0);
            SeekBar slider = new SeekBar(host);
            slider.setProgressBackgroundTintList(ColorStateList.valueOf(colors().track()));
            slider.setProgressTintList(ColorStateList.valueOf(colors().accent()));
            slider.setThumbTintList(ColorStateList.valueOf(colors().accent()));
            slider.setMax(rates.length - 1);
            slider.setContentDescription(t(R.string.op_custom));
            int nearest = 0;
            for (int i = 1; i < rates.length; i++)
                if (Math.abs(rates[i] - peer.appliedMbps) < Math.abs(rates[nearest] - peer.appliedMbps)) nearest = i;
            slider.setProgress(nearest);
            TextView value = SessionWidgets.text(host, rates[nearest] + " Mbps", 14, colors().label(), false);
            slider.setOnSeekBarChangeListener(new SeekBar.OnSeekBarChangeListener() {
                @Override public void onProgressChanged(SeekBar bar, int progress, boolean fromUser) {
                    value.setText(rates[progress] + " Mbps");
                }
                @Override public void onStartTrackingTouch(SeekBar bar) {}
                @Override public void onStopTrackingTouch(SeekBar bar) {
                    host.engine.sendQuality(peer.appliedLongestEdge, peer.appliedFps, rates[bar.getProgress()]);
                }
            });
            row.addView(slider, new LinearLayout.LayoutParams(0, host.dp(48), 1));
            row.addView(value);
            card.addView(row);
        } else {
            String[] labels = new String[choices.size()];
            int selected = -1;
            for (int i = 0; i < choices.size(); i++) {
                Preset choice = choices.get(i);
                labels[i] = t(choice.name) + "\n" + choice.rate + "M";
                if (choice.rate == peer.appliedMbps) selected = i;
            }
            card.addView(SessionWidgets.segments(host, labels, selected, index -> {
                Preset item = choices.get(index);
                host.engine.sendQuality(peer.appliedLongestEdge, peer.appliedFps, item.rate, item.id);
            }), inset(68));
        }
        host.panel.addBlock(card);
    }

    private LinearLayout.LayoutParams inset(int minimum) {
        int height = Math.round(minimum * Math.max(1f, host.getResources().getConfiguration().fontScale));
        var params = new LinearLayout.LayoutParams(-1, host.dp(height));
        params.setMargins(host.dp(5), host.dp(5), host.dp(5), host.dp(5));
        return params;
    }

    private void displays() {
        if (host.tools.remoteApps.scoped() && !peer.supportsLiveSettings) return;
        if (peer.remoteDisplays.isEmpty() && !peer.supportsLiveSettings) return;
        host.panel.addSection(t(R.string.op_screens));
        LinearLayout screens = SessionWidgets.card(host);
        for (int i = 0; !host.tools.remoteApps.scoped() && i < peer.remoteDisplays.size(); i++) {
            var display = peer.remoteDisplays.get(i);
            String label = host.getString(R.string.op_screen_name, i + 1, display.name);
            SessionWidgets.addRow(screens, radio(label, display.id == peer.selectedDisplayId, () -> host.engine.selectDisplay(display.id)));
        }
        if (peer.supportsLiveSettings) SessionWidgets.addRow(screens, SessionWidgets.row(host, 0, t(R.string.op_size),
                peer.videoWidth + " × " + peer.videoHeight, true, () -> host.panel.openOperationsPage(OperationsPage.RESOLUTION)));
        host.panel.addBlock(screens);
    }

    void resolution() {
        host.panel.addSection(t(R.string.op_edge));
        LinearLayout card = SessionWidgets.card(host);
        for (long edge : new long[]{1280, 1920, 2560, 3840, 8192}) {
            if (limit() != null && edge > limit().edge()) continue;
            SessionWidgets.addRow(card, radio(edge == 8192 ? t(R.string.op_native) : String.valueOf(edge), edge == peer.appliedLongestEdge, () -> {
                host.engine.sendQuality(edge, peer.appliedFps, peer.appliedMbps);
                host.panel.openOperationsPage(OperationsPage.DISPLAY);
            }));
        }
        host.panel.addBlock(card);
    }

    private LinearLayout radio(String label, boolean checked, Runnable action) {
        LinearLayout row = new LinearLayout(host);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setMinimumHeight(host.dp(52));
        row.setPadding(host.dp(14), host.dp(6), host.dp(14), host.dp(6));
        RadioButton icon = new RadioButton(host);
        icon.setChecked(checked);
        icon.setButtonTintList(ColorStateList.valueOf(checked ? colors().accent() : colors().detail()));
        icon.setClickable(false);
        icon.setFocusable(false);
        row.addView(icon);
        TextView text = SessionWidgets.text(host, label, 15, colors().label(), false);
        text.setPadding(host.dp(7), 0, 0, 0);
        row.addView(text, new LinearLayout.LayoutParams(0, -2, 1));
        row.setSelected(checked);
        row.setOnClickListener(v -> { if (!checked) action.run(); });
        row.setFocusable(true);
        return row;
    }
}
