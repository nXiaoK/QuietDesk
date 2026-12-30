package local.quietdesk.mobile.session;

import android.app.Activity;
import android.content.Context;
import android.view.View;
import android.widget.LinearLayout;
import android.widget.RadioButton;
import android.widget.RadioGroup;
import android.widget.ScrollView;
import android.widget.Switch;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.R;

/** Initial controls for a new viewer. The active session never writes back temporary changes. */
public record InputPreferences(boolean trackpad, boolean virtualMouse, boolean pointerButtons) {
    private static final String NAME = "quietdesk_input";
    static final InputPreferences DEFAULT = new InputPreferences(false, true, true);

    static InputPreferences read(Context context) {
        var prefs = context.getSharedPreferences(NAME, Context.MODE_PRIVATE);
        return new InputPreferences(prefs.getBoolean("trackpad", DEFAULT.trackpad),
                prefs.getBoolean("virtualMouse", DEFAULT.virtualMouse),
                prefs.getBoolean("pointerButtons", DEFAULT.pointerButtons));
    }

    void save(Context context) {
        context.getSharedPreferences(NAME, Context.MODE_PRIVATE).edit()
                .putBoolean("trackpad", trackpad).putBoolean("virtualMouse", virtualMouse)
                .putBoolean("pointerButtons", pointerButtons).apply();
    }

    void apply(SessionInput input) {
        input.showVirtualMouse = virtualMouse;
        input.showPointerButtons = pointerButtons;
        if (trackpad) input.touchController.setTouchMode(TouchInputController.MODE_TRACKPAD);
    }

    public static void show(Activity activity, MobileUi ui) {
        var settings = read(activity);
        var scroll = new ScrollView(activity);
        LinearLayout list = ui.vertical();
        list.setPadding(ui.dp(20), ui.dp(12), ui.dp(20), ui.dp(12));
        scroll.addView(list);
        list.addView(ui.text(activity.getString(R.string.input_default), 14, ui.muted, true));
        var choices = new RadioGroup(activity);
        RadioButton direct = radio(activity, ui, R.string.panel_direct_touch);
        RadioButton pointer = radio(activity, ui, R.string.panel_pointer);
        choices.addView(direct);
        choices.addView(pointer);
        choices.check((settings.trackpad ? pointer : direct).getId());
        list.addView(choices);
        Switch mouse = toggle(activity, ui, R.string.input_virtual, settings.virtualMouse);
        Switch buttons = toggle(activity, ui, R.string.input_buttons, settings.pointerButtons);
        list.addView(mouse);
        list.addView(buttons);
        list.addView(ui.text(activity.getString(R.string.input_hint), 13, ui.muted, false));
        Runnable commit = () -> new InputPreferences(pointer.isChecked(), mouse.isChecked(), buttons.isChecked()).save(activity);
        choices.setOnCheckedChangeListener((group, id) -> commit.run());
        mouse.setOnCheckedChangeListener((view, enabled) -> commit.run());
        buttons.setOnCheckedChangeListener((view, enabled) -> commit.run());
        ui.alert().setTitle(R.string.input_preferences).setView(scroll)
                .setNeutralButton(R.string.session_game_default, (dialog, which) -> DEFAULT.save(activity))
                .setPositiveButton(android.R.string.ok, null).show();
    }

    private static RadioButton radio(Activity activity, MobileUi ui, int label) {
        var button = new RadioButton(activity);
        button.setId(View.generateViewId());
        button.setTextColor(ui.text);
        button.setMinHeight(ui.dp(48));
        button.setText(label);
        return button;
    }

    private static Switch toggle(Activity activity, MobileUi ui, int label, boolean value) {
        var toggle = new Switch(activity);
        toggle.setTextColor(ui.text);
        toggle.setText(label);
        toggle.setMinHeight(ui.dp(52));
        toggle.setSwitchPadding(ui.dp(12));
        toggle.setChecked(value);
        return toggle;
    }
}
