package local.quietdesk.mobile.session;

import android.app.Activity;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.MotionEvent;
import android.view.View;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import java.util.HashSet;
import java.util.Set;

/** Per-device touch key bindings and pressed contacts. */
final class SessionGameKeys {
    private final SessionActivity host;
    private final SessionState peer;
    private LinearLayout gameKeys;
    boolean gameKeysEnabled;
    private final Set<Integer> heldGameKeys = new HashSet<>();

    SessionGameKeys(SessionActivity host) {
        this.host = host;
        this.peer = host.peer;
    }

    private String gameProfileKey() {
        return "session.gameKeys." + (peer.record.id.isEmpty() ? peer.record.address : peer.record.id);
    }

    String[] gameProfile() {
        String[] saved = GameTouchKeys.parse(host.getPreferences(Activity.MODE_PRIVATE)
                .getString(gameProfileKey(), GameTouchKeys.DEFAULT));
        return saved == null ? GameTouchKeys.parse(GameTouchKeys.DEFAULT) : saved;
    }

    void buildGameKeys() {
        if (gameKeys == null) {
            gameKeys = new LinearLayout(host);
            gameKeys.setGravity(Gravity.BOTTOM);
            gameKeys.setMotionEventSplittingEnabled(true);
            FrameLayout.LayoutParams lp = new FrameLayout.LayoutParams(-1, -2, Gravity.BOTTOM);
            lp.setMargins(host.dp(8), 0, host.dp(8), host.dp(8));
            host.scene.stageLayout.addView(gameKeys, lp);
        }
        gameKeys.removeAllViews();
        String[] keys = gameProfile();
        for (int index = 0; index < keys.length; index++) {
            if (index == 4) gameKeys.addView(new View(host), new LinearLayout.LayoutParams(0, 1, 1f));
            String key = keys[index];
            int code = KeyEvent.keyCodeFromString(switch (key) {
                case "LEFT", "RIGHT", "UP", "DOWN" -> "KEYCODE_DPAD_" + key;
                default -> "KEYCODE_" + key;
            });
            Button button = host.scene.sessionButton(GameKeyPicker.display(host, key), v -> {
                gameKey(code, true);
                gameKey(code, false);
            });
            button.setTextSize(11);
            button.setPadding(0, 0, 0, 0);
            button.setMinWidth(0);
            button.setMinimumWidth(0);
            button.setContentDescription(host.getString(GameKeyPicker.ROLES[index]) + " " + key);
            button.setOnTouchListener((v, event) -> {
                switch (event.getActionMasked()) {
                    case MotionEvent.ACTION_DOWN:
                        if (event.getToolType(0) != MotionEvent.TOOL_TYPE_FINGER) return true;
                        if (gameKey(code, true)) v.setPressed(true);
                        break;
                    case MotionEvent.ACTION_UP:
                    case MotionEvent.ACTION_CANCEL:
                        gameKey(code, false);
                        v.setPressed(false);
                        break;
                    default: break;
                }
                return true;
            });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, host.dp(48), 8f);
            lp.rightMargin = index == keys.length - 1 ? 0 : host.dp(4);
            gameKeys.addView(button, lp);
        }
        syncGameKeys();
    }

    private boolean gameKey(int code, boolean down) {
        if (down) {
            if (!canUseGameKeys() || !heldGameKeys.add(code)) return false;
        } else if (!heldGameKeys.remove(code) || !host.input.canInjectControl()) {
            return false;
        }
        host.engine.sendCommandJson("{\"op\":\"androidKey\",\"keyCode\":" + code + ",\"down\":" + down + "}");
        return true;
    }

    boolean canUseGameKeys() {
        return gameKeysEnabled && host.input.canInjectControl() && host.hasWindowFocus()
                && !host.input.keyboardPanelVisible && !host.panel.operationsVisible && !host.tools.collaboration.isDrawing();
    }

    void clearGameKeys() {
        if (heldGameKeys.isEmpty()) return;
        heldGameKeys.clear();
        host.engine.sendCommandJson("{\"op\":\"releaseInput\"}");
        for (int i = 0; i < gameKeys.getChildCount(); i++) gameKeys.getChildAt(i).setPressed(false);
    }

    void syncGameKeys() {
        if (gameKeys == null) return;
        boolean visible = canUseGameKeys();
        if (!visible) clearGameKeys();
        gameKeys.setVisibility(visible ? View.VISIBLE : View.GONE);
    }

    boolean saveGameProfile(GameTouchKeys.Draft draft) {
        if (!host.input.canInjectControl() || !host.panel.operationsVisible ||
                host.panel.operationsPage != SessionOperations.OperationsPage.GAME) return false;
        clearGameKeys();
        String value = draft.value();
        var edit = host.getPreferences(Activity.MODE_PRIVATE).edit();
        if (GameTouchKeys.DEFAULT.equals(value)) edit.remove(gameProfileKey());
        else edit.putString(gameProfileKey(), value);
        if (!edit.commit()) return false;
        buildGameKeys();
        return true;
    }
}
