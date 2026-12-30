package local.quietdesk.mobile.session;

import android.content.Context;
import local.quietdesk.mobile.MobileUi;

final class SessionPalette {
    static final int BG = 0xFF000000;
    static final int TOOLBAR_ITEM = 0xFFBCBCBC;
    static final int TOOLBAR_ACTIVE = 0xFF1E1E1E;
    static final int PANEL = 0xF5202025;
    static final int CARD = 0xFF5B5B62;
    static final int CARD_DETAIL = 0xFFDEDFE5;
    static final int ACCENT = 0xFF3A7BFC;
    static final int SELECTED_FILL = 0xFF2A67E5;
    static final int SEGMENT_TRACK = 0xFF34373E;
    static final int SEGMENT_IDLE = 0xFFCDCDCF;
    static final int LABEL = 0xFFFFFFFF;
    static final int SECONDARY = 0xFF989899;
    static final int DIVIDER = 0xFF68696F;
    static final int CHEVRON = 0xFFC4C4C7;
    static final int SWITCH_OFF = 0xFF4F5157;
    static final int KEYBOARD_TABS = 0xFF28282F;
    static final int KEYBOARD_BG = 0xFF111114;
    static final int KEY_LABEL = 0xFFF7F7F7;
    static final int MODIFIER_LABEL = 0xFFC7C7C8;
    static final int COMBO_LABEL = 0xFFBDBDBE;
    static final int KEYBOARD_ACCENT = 0xFF3A7DFF;
    static final int CHECKBOX_BORDER = 0xFFD9DCE0;
    static final int CHECKBOX_ON = 0xFF2F74FC;
    static final int CLOSE_DISC = 0xFFE5E5E6;
    static final int PAGE_DOT_ON = 0xFFE2E2E2;
    static final int PAGE_DOT_OFF = 0xFF7A7A7B;
    static final int LAUNCHER = 0xEB575757;
    static final int MOUSE_FILL = 0xEBDEEAFF;
    static final int MOUSE_LINE = 0xFF606B78;
    static final int POINTER_DISC = 0x66444444;
    static final int POINTER_GLYPH = 0x99FFFFFF;
    static final int WHEEL_THUMB = 0xFFBABABA;
    static final int HINT = 0xFF141414;
    static final int TOAST = 0xCC000000;

    // Use the same owner as native controls and alerts. The viewer stays
    // dark even when the surrounding app switches between day and night.
    record Sheet(int panel, int card, int label, int detail, int accent, int tile, int track, int border) {}
    static final Sheet DARK = new Sheet(0xFF141B2A, 0xFF1C2639, 0xFFEDF2FF, 0xFFB6C4DA,
            0xFF9BB8FF, 0xFF293A60, 0xFF101B2D, 0xFF36415A);
    private static final Sheet LIGHT = new Sheet(0xFFF4F6FB, 0xFFFFFFFF, 0xFF14213B, 0xFF505F79,
            0xFF285DD6, 0xFFE9F0FF, 0xFFEDF1F7, 0xFFDCE4F1);
    static Sheet sheet(Context context) {
        return MobileUi.isDark(context) ? DARK : LIGHT;
    }

    private SessionPalette() {}
}
