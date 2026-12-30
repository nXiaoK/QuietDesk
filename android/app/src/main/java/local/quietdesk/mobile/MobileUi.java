package local.quietdesk.mobile;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.Context;
import android.content.res.ColorStateList;
import android.content.res.Configuration;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.ColorFilter;
import android.graphics.Insets;
import android.graphics.Paint;
import android.graphics.PixelFormat;
import android.graphics.Typeface;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.os.Build;
import android.text.InputType;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.Window;
import android.view.WindowInsets;
import android.view.WindowInsetsController;
import android.widget.ArrayAdapter;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.Spinner;
import android.widget.TextView;
import java.util.List;
import java.util.function.Consumer;

/** Shared appearance for the native Android app screens. */
public final class MobileUi {
    public static final int BLUE = 0xFF285DD6;

    public enum Icon {
        MONITOR, LINK, SHARE, SETTINGS, SCAN, CLIPBOARD, EDIT, SEARCH, PLUS,
        CHEVRON, BACK, ARROW, EXTERNAL, MORE, HELP, NETWORK, SERVER, MAPPING,
        HUB, PERSON, UPDATE, EYE, EYE_OFF, CHECK, FILES, TRASH, APPS, POWER, CLOSE
    }

    private final Activity activity;
    public final boolean dark;
    public final int page, surface, text, muted, brand, tint, line, success, danger;

    public MobileUi(Activity activity) {
        this.activity = activity;
        dark = isDark(activity);
        page = dark ? 0xFF141B2A : 0xFFF4F6FB;
        surface = dark ? 0xFF1C2639 : Color.WHITE;
        text = dark ? 0xFFEDF2FF : 0xFF14213B;
        muted = dark ? 0xFFA8B4CE : 0xFF505F79;
        brand = dark ? 0xFF9BB8FF : BLUE;
        tint = dark ? 0xFF293A60 : 0xFFE9F0FF;
        line = dark ? 0xFF36415A : 0xFFDCE4F1;
        success = dark ? 0xFF92E3C5 : 0xFF11684C;
        danger = dark ? 0xFFFF9DA9 : 0xFFAE283D;
    }

    public int dp(int value) {
        return Math.round(value * activity.getResources().getDisplayMetrics().density);
    }

    public LinearLayout vertical() {
        LinearLayout result = new LinearLayout(activity);
        result.setOrientation(LinearLayout.VERTICAL);
        return result;
    }

    public LinearLayout horizontal() {
        LinearLayout result = new LinearLayout(activity);
        result.setOrientation(LinearLayout.HORIZONTAL);
        result.setGravity(Gravity.CENTER_VERTICAL);
        return result;
    }

    public TextView text(String value, float sp, int color, boolean bold) {
        TextView result = new TextView(activity);
        result.setText(value);
        result.setTextSize(sp);
        result.setTextColor(color);
        result.setTypeface(Typeface.create("sans-serif", bold ? Typeface.BOLD : Typeface.NORMAL));
        result.setIncludeFontPadding(false);
        return result;
    }

    public GradientDrawable background(int color, int radius, int border) {
        GradientDrawable result = new GradientDrawable();
        result.setColor(color);
        result.setCornerRadius(dp(radius));
        if (border != Color.TRANSPARENT) result.setStroke(dp(1), border);
        return result;
    }

    public RippleDrawable ripple(int fill, int radius, int border) {
        return new RippleDrawable(ColorStateList.valueOf(dark ? 0x2DE0EAFF : 0x21285DD6),
                background(fill, radius, border), background(Color.WHITE, radius, Color.TRANSPARENT));
    }

    public Button button(String label, boolean primary) {
        Button result = new Button(activity);
        result.setText(label);
        result.setAllCaps(false);
        result.setTextSize(14);
        result.setTextColor(primary ? Color.WHITE : text);
        result.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
        result.setMinHeight(dp(50));
        result.setMinimumWidth(dp(48));
        result.setStateListAnimator(null);
        result.setPadding(dp(10), dp(8), dp(10), dp(8));
        result.setBackgroundTintList(null);
        result.setBackground(ripple(primary ? BLUE : surface, 14, primary ? Color.TRANSPARENT : line));
        return result;
    }

    public EditText input(String hint, String value, int inputType) {
        EditText result = new EditText(activity);
        result.setTextSize(16);
        result.setTextColor(text);
        result.setHintTextColor(muted);
        boolean multiline = (inputType & InputType.TYPE_MASK_CLASS) == InputType.TYPE_CLASS_TEXT
                && (inputType & InputType.TYPE_TEXT_FLAG_MULTI_LINE) != 0;
        result.setSingleLine(!multiline);
        result.setInputType(inputType);
        result.setHint(hint);
        result.setText(value);
        result.setMinHeight(dp(48));
        result.setPadding(dp(12), dp(9), dp(12), dp(9));
        result.setBackground(background(surface, 12, line));
        return result;
    }

    public CheckBox checkbox(int label, boolean checked) {
        CheckBox result = new CheckBox(activity);
        result.setText(label);
        result.setTextColor(text);
        result.setMinHeight(dp(48));
        result.setButtonTintList(new ColorStateList(
                new int[][]{{-android.R.attr.state_enabled}, {android.R.attr.state_checked}, {}},
                new int[]{line, brand, muted}));
        result.setChecked(checked);
        return result;
    }

    /** Style both the collapsed value and rows inflated in the popup context. */
    public Spinner spinner(List<String> values) {
        Spinner result = new Spinner(activity, Spinner.MODE_DROPDOWN);
        result.setMinimumHeight(dp(48));
        result.setBackgroundTintList(ColorStateList.valueOf(brand));
        result.setPopupBackgroundDrawable(background(surface, 12, line));
        ArrayAdapter<String> adapter = new ArrayAdapter<>(activity, android.R.layout.simple_spinner_item, values) {
            private View appearance(View row) {
                TextView label = (TextView) row;
                label.setTextColor(text);
                label.setMinHeight(dp(48));
                return row;
            }

            @Override public View getView(int position, View recycled, ViewGroup parent) {
                return appearance(super.getView(position, recycled, parent));
            }

            @Override public View getDropDownView(int position, View recycled, ViewGroup parent) {
                return appearance(super.getDropDownView(position, recycled, parent));
            }
        };
        adapter.setDropDownViewResource(android.R.layout.simple_spinner_dropdown_item);
        result.setAdapter(adapter);
        return result;
    }

    public Drawable icon(Icon icon, int size, int color) {
        return new LineIcon(icon, dp(size), color);
    }

    public ImageView iconView(Icon icon, int size, int color) {
        ImageView result = new ImageView(activity);
        result.setImageDrawable(icon(icon, size, color));
        result.setScaleType(ImageView.ScaleType.CENTER);
        result.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        return result;
    }

    public ImageView iconButton(Icon icon, String name) {
        ImageView result = iconView(icon, 20, brand);
        result.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_YES);
        result.setContentDescription(name);
        result.setBackground(ripple(Color.TRANSPARENT, 12, Color.TRANSPARENT));
        result.setClickable(true);
        result.setFocusable(true);
        result.setMinimumWidth(dp(48));
        result.setMinimumHeight(dp(48));
        return result;
    }

    public LinearLayout brandHeader() {
        LinearLayout header = horizontal();
        header.setMinimumHeight(dp(56));
        ImageView mark = new ImageView(activity);
        mark.setImageResource(R.drawable.quietdesk_brand);
        mark.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        LinearLayout.LayoutParams markParams = new LinearLayout.LayoutParams(dp(30), dp(30));
        markParams.setMarginEnd(dp(10));
        header.addView(mark, markParams);
        header.addView(text("QuietDesk", 19, text, true),
                new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        return header;
    }

    public android.widget.Switch applicationOnlySwitch(boolean checked) {
        android.widget.Switch toggle = new android.widget.Switch(activity);
        toggle.setText(R.string.remote_apps_only);
        toggle.setTextColor(text);
        toggle.setTextSize(14);
        toggle.setSwitchPadding(dp(6));
        toggle.setMinHeight(dp(48));
        toggle.setChecked(checked);
        toggle.setTooltipText(activity.getString(R.string.remote_apps_only_hint));
        return toggle;
    }

    public LinearLayout bar(String selected, Consumer<String> select) {
        String[] keys = {"devices", "share", "mutual", "settings"};
        String[] labels = {activity.getString(R.string.devices), activity.getString(R.string.sharing),
                activity.getString(R.string.workspace_mutual), activity.getString(R.string.workspace_me)};
        Icon[] marks = {Icon.MONITOR, Icon.SHARE, Icon.HUB, Icon.PERSON};
        LinearLayout bar = horizontal();
        bar.setGravity(Gravity.FILL);
        bar.setBackgroundColor(surface);
        bar.setMinimumHeight(dp(66));

        for (int index = 0; index < keys.length; index++) {
            String key = keys[index];
            boolean active = key.equals(selected);
            LinearLayout tab = vertical();
            tab.setGravity(Gravity.CENTER);
            tab.setMinimumHeight(dp(64));
            tab.setPadding(0, dp(5), 0, dp(5));
            tab.setTag(key);
            tab.setContentDescription(labels[index]);
            tab.setSelected(active);
            tab.setFocusable(true);
            tab.setBackground(ripple(Color.TRANSPARENT, 12, Color.TRANSPARENT));
            tab.setOnClickListener(view -> select.accept(key));

            ImageView mark = iconView(marks[index], 20, active ? brand : muted);
            if (active) mark.setBackground(background(tint, 20, Color.TRANSPARENT));
            tab.addView(mark, new LinearLayout.LayoutParams(dp(53), dp(28)));

            TextView label = text(labels[index], 11, active ? brand : muted, active);
            label.setGravity(Gravity.CENTER);
            label.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
            LinearLayout.LayoutParams labelParams =
                    new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
            labelParams.topMargin = dp(4);
            tab.addView(label, labelParams);
            bar.addView(tab, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f));
        }
        return bar;
    }

    public void showSharingStatus(LinearLayout bar, boolean sharing) {
        LinearLayout tab = bar.findViewWithTag("share");
        if (tab == null || tab.isSelected()) return;
        TextView label = (TextView) tab.getChildAt(1);
        label.setText(sharing ? activity.getString(R.string.sharing_now) : activity.getString(R.string.sharing));
        label.setTextColor(sharing ? success : muted);
        tab.setContentDescription(sharing ? activity.getString(R.string.sharing_now) : activity.getString(R.string.sharing));
    }

    public AlertDialog.Builder alert() {
        return alert(activity);
    }

    /** Use the owner's palette, including an immersive dark session on a light system. */
    public static boolean isDark(Context context) {
        if ((context.getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK)
                == Configuration.UI_MODE_NIGHT_YES) return true;
        android.util.TypedValue light = new android.util.TypedValue();
        return context.getTheme().resolveAttribute(android.R.attr.isLightTheme, light, true)
                && light.data == 0;
    }

    public static AlertDialog.Builder alert(Context context) {
        return new AlertDialog.Builder(context, isDark(context)
                ? R.style.QuietDeskDarkAlert : R.style.QuietDeskLightAlert);
    }

    public void applySystemInsets(View root, int statusColor, int navigationColor) {
        applySystemInsets(root, activity.getWindow(), statusColor, navigationColor);
    }

    @SuppressWarnings("deprecation")
    public void applySystemInsets(View root, Window window, int statusColor, int navigationColor) {
        View decor = window.getDecorView();
        window.setStatusBarColor(Color.TRANSPARENT);
        window.setNavigationBarColor(Color.TRANSPARENT);
        window.setNavigationBarContrastEnforced(false);
        boolean lightStatus = Color.luminance(statusColor) > .45f;
        boolean lightNavigation = Color.luminance(navigationColor) > .45f;
        if (Build.VERSION.SDK_INT >= 30) {
            window.setDecorFitsSystemWindows(false);
            WindowInsetsController controller = window.getInsetsController();
            if (controller != null) {
                int mask = WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS
                        | WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS;
                int appearance = (lightStatus ? WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS : 0)
                        | (lightNavigation ? WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS : 0);
                controller.setSystemBarsAppearance(appearance, mask);
            }
        } else {
            decor.setSystemUiVisibility(View.SYSTEM_UI_FLAG_LAYOUT_STABLE | View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                    | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                    | (lightStatus ? View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR : 0)
                    | (lightNavigation ? View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR : 0));
        }

        int originalLeft = root.getPaddingLeft();
        int originalTop = root.getPaddingTop();
        int originalRight = root.getPaddingRight();
        int originalBottom = root.getPaddingBottom();
        root.setOnApplyWindowInsetsListener((view, insets) -> {
            Insets bars;
            if (Build.VERSION.SDK_INT >= 30) {
                bars = insets.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout() | WindowInsets.Type.ime());
            } else {
                bars = insets.getSystemWindowInsets();
            }
            view.setPadding(originalLeft + bars.left, originalTop + bars.top,
                    originalRight + bars.right, originalBottom + bars.bottom);
            return insets;
        });
        root.requestApplyInsets();
    }

    private static final class LineIcon extends Drawable {
        private final Icon icon;
        private final int size;
        private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);

        LineIcon(Icon icon, int size, int color) {
            this.icon = icon;
            this.size = size;
            paint.setColor(color);
            paint.setStyle(Paint.Style.STROKE);
            paint.setStrokeWidth(1.75f);
            paint.setStrokeCap(Paint.Cap.ROUND);
            paint.setStrokeJoin(Paint.Join.ROUND);
        }

        @Override public void draw(Canvas canvas) {
            canvas.save();
            canvas.translate(getBounds().left, getBounds().top);
            canvas.scale(getBounds().width() / 24f, getBounds().height() / 24f);
            switch (icon) {
                case CLOSE -> {
                    segment(canvas, 6, 6, 18, 18);
                    segment(canvas, 18, 6, 6, 18);
                }
                case FILES -> {
                    segment(canvas, 3, 8, 3, 5);
                    segment(canvas, 3, 5, 10, 5);
                    segment(canvas, 10, 5, 13, 8);
                    canvas.drawRoundRect(3, 8, 21, 20, 2, 2, paint);
                }
                case APPS -> {
                    for (int x : new int[]{3, 14}) for (int y : new int[]{3, 14})
                        canvas.drawRoundRect(x, y, x+7, y+7, 1.5f, 1.5f, paint);
                }
                case POWER -> {
                    canvas.drawArc(3, 3, 21, 21, -53, 286, false, paint);
                    segment(canvas, 12, 2, 12, 11);
                }
                case TRASH -> {
                    segment(canvas, 3, 6, 21, 6);
                    segment(canvas, 9, 3, 15, 3);
                    segment(canvas, 10, 10, 10, 17);
                    segment(canvas, 14, 10, 14, 17);
                    canvas.drawRoundRect(6, 6, 18, 21, 2, 2, paint);
                }
                case MONITOR -> {
                    canvas.drawRoundRect(2.7f, 4, 21.3f, 17, 2, 2, paint);
                    segment(canvas, 12, 17, 12, 21);
                    segment(canvas, 7.5f, 21, 16.5f, 21);
                }
                case LINK -> {
                    canvas.save();
                    canvas.rotate(-36, 12, 12);
                    canvas.drawArc(2, 7, 13, 17, 50, 260, false, paint);
                    canvas.drawArc(11, 7, 22, 17, 230, 260, false, paint);
                    segment(canvas, 8, 12, 16, 12);
                    canvas.restore();
                }
                case HUB -> {
                    canvas.drawArc(3, 3, 21, 21, 196, 125, false, paint);
                    segment(canvas, 19, 2.5f, 19, 7);
                    segment(canvas, 19, 7, 14.5f, 7);
                    canvas.drawArc(3, 3, 21, 21, 16, 125, false, paint);
                    segment(canvas, 5, 21.5f, 5, 17);
                    segment(canvas, 5, 17, 9.5f, 17);
                }
                case PERSON -> {
                    canvas.drawCircle(12, 7.4f, 4, paint);
                    canvas.drawArc(4, 14, 20, 27, 180, 180, false, paint);
                }
                case SHARE -> {
                    canvas.drawRoundRect(2.8f, 5, 20.8f, 17, 2, 2, paint);
                    segment(canvas, 7, 21, 17, 21);
                    segment(canvas, 12, 17, 12, 21);
                    segment(canvas, 11, 13, 21.5f, 2.5f);
                    segment(canvas, 17, 2.5f, 21.5f, 2.5f);
                    segment(canvas, 21.5f, 2.5f, 21.5f, 7);
                }
                case SETTINGS -> {
                    canvas.drawCircle(12, 12, 6.7f, paint);
                    canvas.drawCircle(12, 12, 2.4f, paint);
                    for (int index = 0; index < 8; index++) {
                        canvas.save();
                        canvas.rotate(index * 45, 12, 12);
                        segment(canvas, 12, 2.8f, 12, 5.3f);
                        canvas.restore();
                    }
                }
                case SCAN -> {
                    for (int index = 0; index < 4; index++) {
                        canvas.save();
                        canvas.rotate(index * 90, 12, 12);
                        segment(canvas, 2.7f, 8, 2.7f, 3);
                        segment(canvas, 2.7f, 3, 7.7f, 3);
                        canvas.restore();
                    }
                    canvas.drawRoundRect(8, 8, 11, 11, 0.6f, 0.6f, paint);
                    canvas.drawRoundRect(13, 8, 16, 11, 0.6f, 0.6f, paint);
                    canvas.drawRoundRect(8, 13, 11, 16, 0.6f, 0.6f, paint);
                    segment(canvas, 14, 14, 16, 14);
                    segment(canvas, 16, 14, 16, 16);
                }
                case CLIPBOARD -> {
                    canvas.drawRoundRect(5, 5, 19, 21, 2, 2, paint);
                    canvas.drawRoundRect(9, 2.5f, 15, 7.2f, 1.4f, 1.4f, paint);
                    segment(canvas, 9, 13, 15, 13);
                    segment(canvas, 9, 16.5f, 15, 16.5f);
                }
                case EDIT -> {
                    segment(canvas, 11, 4.5f, 4.5f, 4.5f);
                    segment(canvas, 4.5f, 4.5f, 4.5f, 20);
                    segment(canvas, 4.5f, 20, 19.5f, 20);
                    segment(canvas, 19.5f, 20, 19.5f, 13.5f);
                    segment(canvas, 9, 15, 10, 11.4f);
                    segment(canvas, 10, 11.4f, 18.5f, 3);
                    segment(canvas, 18.5f, 3, 21, 5.5f);
                    segment(canvas, 21, 5.5f, 12.5f, 14.1f);
                    segment(canvas, 12.5f, 14.1f, 9, 15);
                }
                case SEARCH -> {
                    canvas.drawCircle(10.7f, 10.7f, 6.3f, paint);
                    segment(canvas, 15.2f, 15.2f, 20.5f, 20.5f);
                }
                case PLUS -> {
                    segment(canvas, 12, 5, 12, 19);
                    segment(canvas, 5, 12, 19, 12);
                }
                case CHEVRON -> {
                    segment(canvas, 9, 6, 15, 12);
                    segment(canvas, 15, 12, 9, 18);
                }
                case BACK -> arrow(canvas, 180);
                case ARROW -> arrow(canvas, 0);
                case EXTERNAL -> arrow(canvas, -45);
                case MORE -> {
                    dot(canvas, 5, 12);
                    dot(canvas, 12, 12);
                    dot(canvas, 19, 12);
                }
                case HELP -> {
                    canvas.drawCircle(12, 12, 9, paint);
                    canvas.drawArc(9.25f, 6.5f, 14.75f, 12, 180, 225, false, paint);
                    segment(canvas, 14, 11.4f, 12, 13.5f);
                    dot(canvas, 12, 17);
                }
                case NETWORK -> {
                    canvas.drawCircle(12, 5, 2.1f, paint);
                    canvas.drawCircle(5, 17.5f, 2.1f, paint);
                    canvas.drawCircle(19, 17.5f, 2.1f, paint);
                    segment(canvas, 11, 7, 6, 15.4f);
                    segment(canvas, 13, 7, 18, 15.4f);
                    segment(canvas, 7, 17.5f, 17, 17.5f);
                }
                case SERVER -> {
                    canvas.drawRoundRect(3, 4, 21, 11, 2, 2, paint);
                    canvas.drawRoundRect(3, 13, 21, 20, 2, 2, paint);
                    dot(canvas, 7, 7.5f);
                    dot(canvas, 7, 16.5f);
                }
                case MAPPING -> {
                    canvas.drawCircle(5, 6, 2.3f, paint);
                    canvas.drawCircle(19, 18, 2.3f, paint);
                    segment(canvas, 7.4f, 6, 16, 6);
                    canvas.drawArc(12.5f, 6, 19.5f, 12, -90, 180, false, paint);
                    segment(canvas, 16, 12, 8, 12);
                    canvas.drawArc(4.5f, 12, 11.5f, 18, 90, 180, false, paint);
                    segment(canvas, 8, 18, 16.6f, 18);
                }
                case UPDATE -> {
                    canvas.drawCircle(12, 12, 8.8f, paint);
                    arrow(canvas, -90);
                }
                case EYE, EYE_OFF -> {
                    canvas.drawOval(2.5f, 6, 21.5f, 18, paint);
                    canvas.drawCircle(12, 12, 2.7f, paint);
                    if (icon == Icon.EYE_OFF) segment(canvas, 3, 3, 21, 21);
                }
                case CHECK -> {
                    canvas.drawCircle(12, 12, 9, paint);
                    segment(canvas, 7.5f, 12, 10.5f, 15);
                    segment(canvas, 10.5f, 15, 16.5f, 9);
                }
            }
            canvas.restore();
        }

        private void arrow(Canvas canvas, int rotation) {
            canvas.save();
            canvas.rotate(rotation, 12, 12);
            segment(canvas, 4.5f, 12, 19, 12);
            segment(canvas, 13.5f, 6.5f, 19, 12);
            segment(canvas, 19, 12, 13.5f, 17.5f);
            canvas.restore();
        }

        private void dot(Canvas canvas, float x, float y) {
            paint.setStyle(Paint.Style.FILL);
            canvas.drawCircle(x, y, 1.35f, paint);
            paint.setStyle(Paint.Style.STROKE);
        }

        private void segment(Canvas canvas, float x1, float y1, float x2, float y2) {
            canvas.drawLine(x1, y1, x2, y2, paint);
        }

        @Override public void setAlpha(int alpha) { paint.setAlpha(alpha); }
        @Override public void setColorFilter(ColorFilter colorFilter) { paint.setColorFilter(colorFilter); }
        @SuppressWarnings("deprecation")
        @Override public int getOpacity() { return PixelFormat.TRANSLUCENT; }
        @Override public int getIntrinsicWidth() { return size; }
        @Override public int getIntrinsicHeight() { return size; }
    }
}
