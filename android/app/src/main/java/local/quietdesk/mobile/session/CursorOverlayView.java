package local.quietdesk.mobile.session;

import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.RectF;
import android.view.View;

/**
 * Renders the local instant cursor overlay aligned to the video surface bounds, using either
 * the host's PNG `CursorShape` (with exact hotspot) or a crisp vector arrow fallback.
 */
public final class CursorOverlayView extends View {
    private final Paint bitmapPaint = new Paint(Paint.FILTER_BITMAP_FLAG | Paint.ANTI_ALIAS_FLAG);
    private final Paint virtualBitmapPaint = new Paint(bitmapPaint);
    private final Paint fillPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint strokePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Path fallbackArrow = new Path();
    private final RectF dstRect = new RectF();

    private Bitmap cursorBitmap;
    private double logicalWidth = 16.0;
    private double logicalHeight = 24.0;
    private double hotSpotX = 0.0;
    private double hotSpotY = 0.0;
    private double normX = 0.5;
    private double normY = 0.5;
    private int remoteWidth = 1920;
    private int remoteHeight = 1080;
    private boolean cursorVisible = true;
    private boolean movingHandle;
    private float virtualZoom;
    private final Paint handlePaint = new Paint(Paint.ANTI_ALIAS_FLAG);

    void setMovingHandle(boolean active) {
        movingHandle = active;
        invalidate();
    }

    void setVirtualZoom(float zoom) {
        if (virtualZoom == zoom) return;
        virtualZoom = zoom;
        invalidate();
    }

    public CursorOverlayView(Context context) {
        super(context);
        setWillNotDraw(false);
        setClickable(false);
        setFocusable(false);

        float density = context.getResources().getDisplayMetrics().density;
        virtualBitmapPaint.setShadowLayer(1.2f * density, 0, 0, 0xE6FFFFFF);
        fallbackArrow.moveTo(0, 0);
        fallbackArrow.lineTo(0, 18f * density);
        fallbackArrow.lineTo(4.8f * density, 14.2f * density);
        fallbackArrow.lineTo(8.2f * density, 21.0f * density);
        fallbackArrow.lineTo(10.6f * density, 19.8f * density);
        fallbackArrow.lineTo(7.2f * density, 13.0f * density);
        fallbackArrow.lineTo(13.0f * density, 13.0f * density);
        fallbackArrow.close();

        fillPaint.setStyle(Paint.Style.FILL);
        fillPaint.setColor(Color.WHITE);

        strokePaint.setStyle(Paint.Style.STROKE);
        strokePaint.setColor(Color.BLACK);
        strokePaint.setStrokeJoin(Paint.Join.ROUND);
        strokePaint.setStrokeWidth(Math.max(1.5f, 1.1f * density));
    }

    public void setCursorPosition(double nx, double ny) {
        if (!Double.isFinite(nx) || !Double.isFinite(ny)) return;
        this.normX = Math.max(0.0, Math.min(1.0, nx));
        this.normY = Math.max(0.0, Math.min(1.0, ny));
        invalidate();
    }

    public double getNormX() {
        return normX;
    }

    public double getNormY() {
        return normY;
    }

    public void setRemoteDimensions(int width, int height) {
        this.remoteWidth = Math.max(320, width);
        this.remoteHeight = Math.max(240, height);
        invalidate();
    }

    public void setCursorVisible(boolean visible) {
        if (this.cursorVisible != visible) {
            this.cursorVisible = visible;
            invalidate();
        }
    }

    public void updateShape(byte[] pngBytes, double logicalW, double logicalH, double hotX, double hotY) {
        if (pngBytes != null && pngBytes.length > 0 && pngBytes.length <= 256 * 1024
                && logicalW >= .5 && logicalW <= 256 && logicalH >= .5 && logicalH <= 256
                && hotX >= 0 && hotX <= logicalW && hotY >= 0 && hotY <= logicalH) {
            this.cursorBitmap = BitmapFactory.decodeByteArray(pngBytes, 0, pngBytes.length);
            this.logicalWidth = logicalW;
            this.logicalHeight = logicalH;
            this.hotSpotX = hotX;
            this.hotSpotY = hotY;
        } else {
            this.cursorBitmap = null;
        }
        invalidate();
    }

    @Override
    protected void onDraw(Canvas canvas) {
        super.onDraw(canvas);
        if (!cursorVisible || getWidth() <= 1 || getHeight() <= 1) {
            return;
        }
        float px = (float) (normX * getWidth());
        float py = (float) (normY * getHeight());
        // Cancel only the enclosing desktop's scale, pivoting on the exact input
        // location. Host bitmap, fallback arrow and move handle stay aligned.
        if (virtualZoom > 0) {
            canvas.save();
            canvas.scale(1 / virtualZoom, 1 / virtualZoom, px, py);
        }

        if (movingHandle) {
            float unit = getResources().getDisplayMetrics().density;
            canvas.save();
            canvas.translate(px, py);
            canvas.scale(unit, unit);
            handlePaint.setColor(SessionPalette.ACCENT);
            handlePaint.setStrokeWidth(2.2f);
            handlePaint.setStrokeCap(Paint.Cap.ROUND);
            for (int i = 0; i < 4; i++) {
                canvas.drawLine(0, 0, 0, -10, handlePaint);
                canvas.drawLine(-3, -7, 0, -10, handlePaint);
                canvas.drawLine(3, -7, 0, -10, handlePaint);
                canvas.rotate(90);
            }
            canvas.restore();
        } else if (cursorBitmap != null && !cursorBitmap.isRecycled()) {
            float scale;
            if (virtualZoom > 0) {
                float longest = (float) Math.max(logicalWidth, logicalHeight);
                scale = getResources().getDisplayMetrics().density * Math.min(42, Math.max(28, longest)) / longest;
            } else {
                float scaleX = (float) getWidth() / remoteWidth;
                float scaleY = (float) getHeight() / remoteHeight;
                scale = Math.max(0.65f, Math.min(2.2f, Math.min(scaleX, scaleY)));
            }
            float drawW = (float) logicalWidth * scale;
            float drawH = (float) logicalHeight * scale;
            float hx = (float) hotSpotX * scale;
            float hy = (float) hotSpotY * scale;
            dstRect.set(px - hx, py - hy, px - hx + drawW, py - hy + drawH);
            canvas.drawBitmap(cursorBitmap, null, dstRect, virtualZoom > 0 ? virtualBitmapPaint : bitmapPaint);
        } else {
            canvas.save();
            canvas.translate(px, py);
            canvas.drawPath(fallbackArrow, fillPaint);
            canvas.drawPath(fallbackArrow, strokePaint);
            canvas.restore();
        }
        if (virtualZoom > 0) canvas.restore();
    }
}
