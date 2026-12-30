package local.quietdesk.mobile.host;

import android.accessibilityservice.AccessibilityService;
import android.accessibilityservice.GestureDescription;
import android.app.KeyguardManager;
import android.content.ComponentName;
import android.content.Context;
import android.graphics.Path;
import android.graphics.Rect;
import android.os.Build;
import android.os.Bundle;
import android.os.PowerManager;
import android.os.SystemClock;
import android.provider.Settings;
import android.text.TextUtils;
import android.util.DisplayMetrics;
import android.view.WindowManager;
import android.view.accessibility.AccessibilityEvent;
import android.view.accessibility.AccessibilityNodeInfo;
import java.util.concurrent.atomic.AtomicReference;
import org.json.JSONObject;

/**
 * Rootless control injection service for Android Host Mode (`M-WP8`).
 *
 * <p>Gestures, global actions, and focused text input require a bound Accessibility service,
 * an active host session with local control enabled, and an interactive display with no keyguard.
 * Focused node lookup occurs only on demand for authorized text input.
 */
public final class QuietDeskAccessibilityService extends AccessibilityService {
    private static final AtomicReference<QuietDeskAccessibilityService> ACTIVE =
            new AtomicReference<>(null);

    private float downX = -1f;
    private float downY = -1f;
    private float lastX = -1f;
    private float lastY = -1f;
    private long downTimeMs = 0L;
    private boolean dragging = false;
    private GestureDescription.StrokeDescription activeStroke = null;

    public static boolean isServiceConnected() {
        return ACTIVE.get() != null;
    }

    private boolean offersLockScreen() {
        return Build.VERSION.SDK_INT >= 30
                && getSystemActions().stream().anyMatch(action -> action.getId() == GLOBAL_ACTION_LOCK_SCREEN);
    }

    public static boolean canLockScreen() {
        QuietDeskAccessibilityService service = ACTIVE.get();
        return service != null && service.offersLockScreen();
    }

    static String submitRemoteLockScreen() {
        QuietDeskAccessibilityService service = ACTIVE.get();
        if (service == null || !HostCaptureService.isRemoteControlAllowed() || !service.offersLockScreen()) {
            return "denied";
        }
        return service.performGlobalAction(GLOBAL_ACTION_LOCK_SCREEN) ? "submitted" : "failed";
    }

    static void lockScreenAfterIDSession() {
        QuietDeskAccessibilityService service = ACTIVE.get();
        if (service != null && service.offersLockScreen()) service.performGlobalAction(GLOBAL_ACTION_LOCK_SCREEN);
    }

    public static boolean isSettingChecked(Context context) {
        if (context == null) {
            return false;
        }
        String enabled = Settings.Secure.getString(
                context.getContentResolver(), Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES);
        if (enabled == null || enabled.isEmpty()) {
            return false;
        }
        ComponentName expected = new ComponentName(context, QuietDeskAccessibilityService.class);
        TextUtils.SimpleStringSplitter splitter = new TextUtils.SimpleStringSplitter(':');
        splitter.setString(enabled);
        while (splitter.hasNext()) {
            ComponentName item = ComponentName.unflattenFromString(splitter.next());
            if (expected.equals(item)) {
                return true;
            }
        }
        return false;
    }

    public static void cancelActiveGesture() {
        QuietDeskAccessibilityService svc = ACTIVE.get();
        if (svc != null) {
            svc.finishActiveGesture();
        }
    }

    public static void dispatchHostControlEvent(JSONObject ev) {
        if (ev == null) {
            return;
        }
        QuietDeskAccessibilityService svc = ACTIVE.get();
        if (svc == null
                || !HostCaptureService.isSharingActive()
                || !HostCaptureService.isRemoteControlAllowed()) {
            return;
        }
        if (svc.getSystemService(KeyguardManager.class).isKeyguardLocked()
                || !svc.getSystemService(PowerManager.class).isInteractive()) {
            svc.resetPointerState();
            return;
        }
        String type = ev.optString("event", "");
        switch (type) {
            case "injectGesture":
                svc.handleGesture(ev);
                break;
            case "globalAction":
                svc.handleGlobalAction(ev.optString("action", ""));
                break;
            case "typeText":
                svc.handleTypeText(
                        ev.optString("text", ""), ev.optBoolean("submitReturn", false));
                break;
            case "keyAction":
                svc.handleKeyAction(ev.optString("action", ""));
                break;
            default:
                break;
        }
    }

    @Override
    protected void onServiceConnected() {
        super.onServiceConnected();
        resetPointerState();
        ACTIVE.set(this);
        HostCaptureService.refreshControlConnection();
    }

    @Override
    public void onSystemActionsChanged() {
        HostCaptureService.refreshControlConnection();
    }

    @Override
    public void onAccessibilityEvent(AccessibilityEvent event) {
        // Event stream is intentionally unused; focus lookup occurs strictly on-demand during
        // authenticated remote text input.
    }

    @Override
    public void onInterrupt() {
        resetPointerState();
    }

    @Override
    public boolean onUnbind(android.content.Intent intent) {
        resetPointerState();
        if (ACTIVE.compareAndSet(this, null)) HostCaptureService.refreshControlConnection();
        return super.onUnbind(intent);
    }

    @Override
    public void onDestroy() {
        resetPointerState();
        if (ACTIVE.compareAndSet(this, null)) HostCaptureService.refreshControlConnection();
        super.onDestroy();
    }

    private synchronized void resetPointerState() {
        downX = -1f;
        downY = -1f;
        lastX = -1f;
        lastY = -1f;
        downTimeMs = 0L;
        dragging = false;
        activeStroke = null;
    }

    private int[] currentScreenSize() {
        WindowManager wm = (WindowManager) getSystemService(Context.WINDOW_SERVICE);
        if (wm != null) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                Rect bounds = wm.getCurrentWindowMetrics().getBounds();
                if (bounds.width() > 0 && bounds.height() > 0) {
                    return new int[]{bounds.width(), bounds.height()};
                }
            } else {
                DisplayMetrics dm = new DisplayMetrics();
                wm.getDefaultDisplay().getRealMetrics(dm);
                if (dm.widthPixels > 0 && dm.heightPixels > 0) {
                    return new int[]{dm.widthPixels, dm.heightPixels};
                }
            }
        }
        DisplayMetrics fallback = getResources().getDisplayMetrics();
        return new int[]{Math.max(1, fallback.widthPixels), Math.max(1, fallback.heightPixels)};
    }

    private float clampCoord(double norm, int maxPx) {
        double clamped = Math.max(0.0, Math.min(1.0, norm));
        float px = (float) (clamped * Math.max(1, maxPx - 1));
        return Math.max(1f, Math.min(Math.max(1f, maxPx - 2f), px));
    }

    private synchronized void finishActiveGesture() {
        if (activeStroke != null) {
            Path releasePath = new Path();
            releasePath.moveTo(lastX, lastY);
            try {
                GestureDescription.StrokeDescription end =
                        activeStroke.continueStroke(releasePath, 0L, 12L, false);
                dispatchGesture(new GestureDescription.Builder().addStroke(end).build(), null, null);
            } catch (IllegalArgumentException | IllegalStateException ignored) {
            }
        }
        resetPointerState();
    }

    private synchronized void handleGesture(JSONObject ev) {
        String kind = ev.optString("kind", "");
        int[] size = currentScreenSize();
        float px = clampCoord(ev.optDouble("x", 0.5), size[0]);
        float py = clampCoord(ev.optDouble("y", 0.5), size[1]);

        switch (kind) {
            case "touchDown": {
                downX = px;
                downY = py;
                lastX = px;
                lastY = py;
                downTimeMs = SystemClock.uptimeMillis();
                dragging = false;
                activeStroke = null;
                break;
            }
            case "dragMove": {
                if (downX < 0f || downY < 0f) {
                    break;
                }
                float dx = px - downX;
                float dy = py - downY;
                if (!dragging && Math.hypot(dx, dy) < 8.0) {
                    break;
                }
                Path segment = new Path();
                segment.moveTo(lastX, lastY);
                segment.lineTo(px, py);
                try {
                    if (activeStroke == null) {
                        activeStroke = new GestureDescription.StrokeDescription(segment, 0L, 28L, true);
                    } else {
                        activeStroke = activeStroke.continueStroke(segment, 0L, 28L, true);
                    }
                    dragging = true;
                    lastX = px;
                    lastY = py;
                    dispatchGesture(
                            new GestureDescription.Builder().addStroke(activeStroke).build(),
                            null,
                            null);
                } catch (Exception ignored) {
                    activeStroke = null;
                }
                break;
            }
            case "touchUp": {
                if (dragging && activeStroke != null) {
                    Path endPath = new Path();
                    endPath.moveTo(lastX, lastY);
                    endPath.lineTo(px, py);
                    try {
                        GestureDescription.StrokeDescription finish =
                                activeStroke.continueStroke(endPath, 0L, 20L, false);
                        dispatchGesture(
                                new GestureDescription.Builder().addStroke(finish).build(),
                                null,
                                null);
                    } catch (Exception ignored) {
                    }
                } else if (downX >= 0f && downY >= 0f) {
                    long heldMs = Math.max(0L, SystemClock.uptimeMillis() - downTimeMs);
                    long tapDur = heldMs >= 450L ? 550L : 42L;
                    Path tapPath = new Path();
                    tapPath.moveTo(px, py);
                    try {
                        GestureDescription.Builder b = new GestureDescription.Builder();
                        b.addStroke(new GestureDescription.StrokeDescription(tapPath, 0L, tapDur));
                        if (ev.optBoolean("doubleTap", false) && tapDur < 100L) {
                            b.addStroke(new GestureDescription.StrokeDescription(tapPath, 75L, 38L));
                        }
                        dispatchGesture(b.build(), null, null);
                    } catch (Exception ignored) {
                    }
                }
                resetPointerState();
                break;
            }
            case "longPress": {
                Path lp = new Path();
                lp.moveTo(px, py);
                try {
                    GestureDescription g = new GestureDescription.Builder()
                            .addStroke(new GestureDescription.StrokeDescription(lp, 0L, 580L))
                            .build();
                    dispatchGesture(g, null, null);
                } catch (Exception ignored) {
                }
                break;
            }
            case "scroll": {
                int vert = ev.optInt("vertical", 0);
                int horiz = ev.optInt("horizontal", 0);
                if (vert == 0 && horiz == 0) {
                    break;
                }
                // Wheel positive vertical = scroll up (finger drags downward); negative = scroll down (finger drags upward).
                float scalePx = Math.min(size[0], size[1]) * 0.22f;
                float moveY = Math.max(-scalePx, Math.min(scalePx, (vert / 120f) * (scalePx * 0.65f)));
                float moveX = Math.max(-scalePx, Math.min(scalePx, (-horiz / 120f) * (scalePx * 0.65f)));
                if (Math.hypot(moveX, moveY) < 6f) {
                    moveY = vert != 0 ? Math.copySign(28f, vert) : 0f;
                    moveX = horiz != 0 ? Math.copySign(28f, -horiz) : 0f;
                }
                float endX = Math.max(4f, Math.min(size[0] - 4f, px + moveX));
                float endY = Math.max(4f, Math.min(size[1] - 4f, py + moveY));
                Path swipe = new Path();
                swipe.moveTo(px, py);
                swipe.lineTo(endX, endY);
                try {
                    GestureDescription g = new GestureDescription.Builder()
                            .addStroke(new GestureDescription.StrokeDescription(swipe, 0L, 95L))
                            .build();
                    dispatchGesture(g, null, null);
                } catch (Exception ignored) {
                }
                break;
            }
            default:
                break;
        }
    }

    private void handleGlobalAction(String action) {
        switch (action) {
            case "back":
                performGlobalAction(GLOBAL_ACTION_BACK);
                break;
            case "home":
                performGlobalAction(GLOBAL_ACTION_HOME);
                break;
            case "recents":
                performGlobalAction(GLOBAL_ACTION_RECENTS);
                break;
            case "notifications":
                performGlobalAction(GLOBAL_ACTION_NOTIFICATIONS);
                break;
            case "lockScreen":
                performGlobalAction(GLOBAL_ACTION_LOCK_SCREEN);
                break;
            default:
                break;
        }
    }

    private AccessibilityNodeInfo findEditableFocus() {
        AccessibilityNodeInfo focus = findFocus(AccessibilityNodeInfo.FOCUS_INPUT);
        if (focus != null && focus.isEditable()) {
            return focus;
        }
        if (focus != null) {
            focus.recycle();
        }
        AccessibilityNodeInfo root = getRootInActiveWindow();
        if (root == null) {
            return null;
        }
        AccessibilityNodeInfo sub = root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT);
        root.recycle();
        if (sub != null && sub.isEditable()) {
            return sub;
        }
        if (sub != null) {
            sub.recycle();
        }
        return null;
    }

    private void handleTypeText(String insertText, boolean submitReturn) {
        if ((insertText == null || insertText.isEmpty()) && !submitReturn) {
            return;
        }
        AccessibilityNodeInfo node = findEditableFocus();
        if (node == null) {
            return;
        }
        try {
            if (insertText != null && !insertText.isEmpty()) {
                CharSequence raw = node.isPassword() ? "" : node.getText();
                // Hint text is sometimes returned in getText() when isShowingHintText() is true (API 26+).
                String existing = (raw == null || node.isShowingHintText()) ? "" : raw.toString();
                int start = node.getTextSelectionStart();
                int end = node.getTextSelectionEnd();
                String updated;
                int newCursor;
                if (!node.isPassword()
                        && start >= 0
                        && end >= start
                        && end <= existing.length()) {
                    updated = existing.substring(0, start) + insertText + existing.substring(end);
                    newCursor = start + insertText.length();
                } else if (!node.isPassword()) {
                    updated = existing + insertText;
                    newCursor = updated.length();
                } else {
                    // Password field masks existing text; set text directly without reading masked bullets.
                    updated = insertText;
                    newCursor = updated.length();
                }
                Bundle setArgs = new Bundle();
                setArgs.putCharSequence(
                        AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, updated);
                node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, setArgs);

                Bundle selArgs = new Bundle();
                selArgs.putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, newCursor);
                selArgs.putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, newCursor);
                node.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, selArgs);
            }
            if (submitReturn) {
                triggerImeEnterOrNewline(node);
            }
        } finally {
            node.recycle();
        }
    }

    private void handleKeyAction(String action) {
        AccessibilityNodeInfo node = findEditableFocus();
        if (node == null) {
            return;
        }
        try {
            if ("enter".equals(action)) {
                triggerImeEnterOrNewline(node);
                return;
            }
            if (node.isPassword()) {
                if ("backspace".equals(action) || "forwardDelete".equals(action)) {
                    Bundle clearArgs = new Bundle();
                    clearArgs.putCharSequence(
                            AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, "");
                    node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, clearArgs);
                }
                return;
            }
            CharSequence raw = node.getText();
            String existing = (raw == null || node.isShowingHintText()) ? "" : raw.toString();
            if (existing.isEmpty()) {
                return;
            }
            int start = node.getTextSelectionStart();
            int end = node.getTextSelectionEnd();
            if (start < 0 || end < start || end > existing.length()) {
                start = existing.length();
                end = existing.length();
            }
            String updated = existing;
            int newCursor = start;
            if (start != end) {
                updated = existing.substring(0, start) + existing.substring(end);
            } else if ("backspace".equals(action) && start > 0) {
                int cut = Character.offsetByCodePoints(existing, start, -1);
                updated = existing.substring(0, cut) + existing.substring(start);
                newCursor = cut;
            } else if ("forwardDelete".equals(action) && start < existing.length()) {
                int cut = Character.offsetByCodePoints(existing, start, 1);
                updated = existing.substring(0, start) + existing.substring(cut);
            }
            Bundle setArgs = new Bundle();
            setArgs.putCharSequence(
                    AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, updated);
            node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, setArgs);
            Bundle selArgs = new Bundle();
            selArgs.putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, newCursor);
            selArgs.putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, newCursor);
            node.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, selArgs);
        } finally {
            node.recycle();
        }
    }

    private void triggerImeEnterOrNewline(AccessibilityNodeInfo node) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            boolean handled = node.performAction(
                    AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.getId());
            if (handled) {
                return;
            }
        }
        if ((node.getInputType() & android.text.InputType.TYPE_TEXT_FLAG_MULTI_LINE) != 0
                && !node.isPassword()) {
            CharSequence raw = node.getText();
            String existing = (raw == null || node.isShowingHintText()) ? "" : raw.toString();
            Bundle setArgs = new Bundle();
            setArgs.putCharSequence(
                    AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, existing + "\n");
            node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, setArgs);
        }
    }
}
