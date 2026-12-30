#pragma once
#include <SDL.h>

#define QD_DRAWER_WIDTH 366
#define QD_DRAWER_HEADER 84
#define QD_ROW 48

typedef struct {
    const char *title;
    const char *detail;
    int enabled;
} QDRow;
typedef struct {
    const char *title;
    const char *subtitle;
    const QDRow *rows;
    int count;
} QDList;

int qd_draw_list(SDL_Renderer *renderer, const QDList *list, int first, int selected,
                 int width, int height, int output_width, int output_height);
