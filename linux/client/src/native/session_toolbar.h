#pragma once
#include <SDL.h>

// Geometry is in logical window points. Rust owns strings and commands.
// Draw calls consume text synchronously and cache only pixels.
typedef struct {
    SDL_Rect rect;
    int fill, ink, icon, style;
    const char *label;
} QDCell;

typedef struct {
    SDL_Texture *image;
    SDL_Rect pixels;
} QDSheet;

#define QD_TOOLBAR_HEIGHT 50
int qd_sheet_update(SDL_Renderer *renderer, QDSheet *sheet, const QDCell *cells, int count,
                    int width, int height, int pixels_w, int pixels_h);
