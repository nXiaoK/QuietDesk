package local.quietdesk.mobile.account;

import android.app.Activity;
import android.content.Intent;
import android.view.View;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.R;
import org.json.JSONObject;

import static android.view.ViewGroup.LayoutParams.MATCH_PARENT;
import static android.view.ViewGroup.LayoutParams.WRAP_CONTENT;
import static local.quietdesk.mobile.account.AccountActivity.object;

/** Stable controls across background directory and relay updates. */
public final class ProfileCard extends LinearLayout {
    private final Activity owner;
    private final MobileUi ui;
    private final TextView name, detail, notice;
    private final Button account, devices, notes;

    public ProfileCard(Activity owner, MobileUi ui) {
        super(owner);
        this.owner = owner;
        this.ui = ui;
        setOrientation(VERTICAL);
        setBackground(ui.background(ui.surface, 18, ui.line));
        setPadding(ui.dp(15), ui.dp(16), ui.dp(15), ui.dp(14));
        LinearLayout header = ui.horizontal();
        var avatar = ui.iconView(MobileUi.Icon.PERSON, 28, ui.brand);
        avatar.setBackground(ui.background(ui.tint, 24, 0));
        header.addView(avatar, new LayoutParams(ui.dp(48), ui.dp(48)));
        LinearLayout copy = ui.vertical();
        copy.setPaddingRelative(ui.dp(12), 0, 0, 0);
        name = ui.text("", 19, ui.text, true);
        name.setAccessibilityHeading(true);
        copy.addView(name);
        detail = ui.text("", 13, ui.muted, false);
        detail.setPadding(0, ui.dp(5), 0, 0);
        copy.addView(detail);
        header.addView(copy, new LayoutParams(0, WRAP_CONTENT, 1f));
        addView(header);
        notice = ui.text("", 14, ui.danger, false);
        notice.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        add(notice, 9);
        account = ui.button("", true);
        account.setOnClickListener(v -> owner.startActivity(new Intent(owner, AccountActivity.class)));
        add(account, 15);
        devices = ui.button(owner.getString(R.string.profile_devices), false);
        devices.setOnClickListener(v -> owner.startActivity(new Intent(owner, AccountActivity.class)
                .putExtra(AccountActivity.EXTRA_DEVICES, true)));
        add(devices, 8);
        notes = ui.button(owner.getString(R.string.profile_notes), false);
        notes.setOnClickListener(v -> owner.startActivity(new Intent(owner, SessionNotesActivity.class)));
        add(notes, 8);
        update(AccountManager.get(owner).state());
    }

    private void add(View item, int spacing) {
        LayoutParams layout = new LayoutParams(MATCH_PARENT, WRAP_CONTENT);
        layout.topMargin = ui.dp(spacing);
        addView(item, layout);
    }

    public void update(JSONObject state) {
        JSONObject user = object(state, "account"), server = object(state, "server");
        String phase = state.optString("phase");
        boolean signedIn = "loggedIn".equals(phase), suspended = "suspended".equals(phase);
        if (signedIn || suspended) {
            String display = user.optString("displayName"), handle = user.optString("username");
            name.setText(!display.trim().isEmpty() ? display : !handle.trim().isEmpty() ? handle : owner.getString(R.string.settings_account));
            String origin = server.optString("name");
            if (origin.trim().isEmpty()) origin = server.optString("url");
            String info = !handle.trim().isEmpty() && !display.trim().isEmpty() && !display.equals(handle) ? handle : "";
            if (!origin.trim().isEmpty()) info += (info.isEmpty() ? "" : " · ") + origin;
            detail.setText(info);
            account.setText(R.string.profile_manage);
        } else {
            name.setText("loggingIn".equals(phase) ? R.string.profile_signing : R.string.profile_guest);
            detail.setText(R.string.profile_hint);
            account.setText(R.string.hub_login);
        }
        notice.setText(suspended ? R.string.profile_suspended : R.string.profile_unreachable);
        notice.setVisibility(suspended || (signedIn && !server.optBoolean("reachable")) ? VISIBLE : GONE);
        devices.setVisibility(signedIn ? VISIBLE : GONE);
        notes.setVisibility(SessionNotesScope.from(state) == null ? GONE : VISIBLE);
    }
}
