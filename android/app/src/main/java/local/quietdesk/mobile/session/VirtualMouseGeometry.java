package local.quietdesk.mobile.session;

/** Stage coordinates in pixels. The remote resolution and zoom never resize the controls. */
final class VirtualMouseGeometry {
    static final int BODY_WIDTH = 110, BODY_HEIGHT = 122, CLOSE_WIDTH = 44, WHEEL_SPACE = 48;
    static final int GAP_X = 14, GAP_Y = 8;
    final float right, bottom;

    VirtualMouseGeometry(int width, int height, float density) {
        right = Math.max(0, width - (BODY_WIDTH + GAP_X + CLOSE_WIDTH + 4) * density);
        bottom = Math.max(0, height - (BODY_HEIGHT + GAP_Y + 12) * density);
    }

    // Preserve the current pan (including any spare letterbox space) until the hotspot
    // reaches the working edge. Only then slide the video under the stationary mouse.
    static float reveal(float pan, float start, float length, float limit, double normalized) {
        float lower = Math.min(0, limit - start - length);
        float upper = Math.max(0, -start);
        float location = start + (float) (normalized * length);
        return Math.min(limit - location, Math.max(-location, Math.max(lower, Math.min(upper, pan))));
    }

    static float pressure(float previous, float step, float tip, float limit) {
        if (step == 0) return previous;
        if (tip + step > limit) return Math.max(0, previous) + tip + step - limit;
        if (tip + step < 0) return Math.min(0, previous) + tip + step;
        return 0;
    }

    static float speed(float pressure, float density) {
        float push = Math.abs(pressure) / density - 5;
        return push <= 0 ? 0 : Math.copySign(Math.min(540, 200 + 20 * push) * density, pressure);
    }
}
