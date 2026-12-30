#include <SDL.h>
#include <pango/pangocairo.h>

#include "session_toolbar.h"
#define TOOLBAR_HEIGHT QD_TOOLBAR_HEIGHT
static void color(cairo_t *cr, unsigned rgb) {
    cairo_set_source_rgb(cr, ((rgb >> 16) & 255) / 255.0, ((rgb >> 8) & 255) / 255.0, (rgb & 255) / 255.0);
}

static void rounded(cairo_t *cr, SDL_Rect rect) {
    double r = MIN(8,MIN(rect.w,rect.h)/2.0), x = rect.x, y = rect.y, w = rect.w, h = rect.h;
    const double pi = G_PI;
    cairo_new_sub_path(cr);
    cairo_arc(cr, x + w - r, y + r, r, -pi / 2, 0);
    cairo_arc(cr, x + w - r, y + h - r, r, 0, pi / 2);
    cairo_arc(cr, x + r, y + h - r, r, pi / 2, pi);
    cairo_arc(cr, x + r, y + r, r, pi, 3 * pi / 2);
    cairo_close_path(cr);
}

static void text(cairo_t *cr, const char *value, const char *font, unsigned rgb,
                 SDL_Rect rect, int lines, PangoAlignment alignment, PangoEllipsizeMode overflow) {
    if (rect.w <= 0 || rect.h <= 0) return;
    PangoLayout *layout = pango_cairo_create_layout(cr);
    PangoFontDescription *description = pango_font_description_from_string(font);
    pango_layout_set_font_description(layout, description);
    pango_font_description_free(description);
    pango_layout_set_text(layout, value, -1);
    pango_layout_set_width(layout, rect.w * PANGO_SCALE);
    pango_layout_set_height(layout, -lines);
    pango_layout_set_wrap(layout, PANGO_WRAP_WORD_CHAR);
    pango_layout_set_ellipsize(layout, overflow);
    pango_layout_set_alignment(layout, alignment);
    PangoRectangle logical;
    pango_layout_get_pixel_extents(layout, NULL, &logical);
    cairo_save(cr);
    cairo_rectangle(cr, rect.x, rect.y, rect.w, rect.h);
    cairo_clip(cr);
    color(cr, rgb);
    cairo_move_to(cr, rect.x, rect.y + (rect.h - logical.height) / 2 - logical.y);
    pango_cairo_show_layout(cr, layout);
    cairo_restore(cr);
    g_object_unref(layout);
}

// Pango supplies UTF-8 byte offsets. Use the same logical font and
// wrap mode as the painter, so consented chat respects grapheme clusters.
int qd_text_lines(const char *value,int width,int *offsets,int capacity) {
    if (!value || width<=0 || !offsets || capacity<1) return 0;
    cairo_surface_t *surface=cairo_image_surface_create(CAIRO_FORMAT_ARGB32,1,1);
    cairo_t *cr=cairo_create(surface);
    PangoLayout *layout=pango_cairo_create_layout(cr);
    PangoFontDescription *font=pango_font_description_from_string("Sans 9");
    pango_layout_set_font_description(layout,font);
    pango_font_description_free(font);
    pango_layout_set_width(layout,width*PANGO_SCALE);
    pango_layout_set_wrap(layout,PANGO_WRAP_WORD_CHAR);
    pango_layout_set_text(layout,value,-1);
    int n=0;
    for (GSList *l=pango_layout_get_lines_readonly(layout); l && n<capacity; l=l->next) {
        PangoLayoutLine *line=l->data;
        offsets[n++]=line->start_index;
    }
    g_object_unref(layout);
    cairo_destroy(cr);
    cairo_surface_destroy(surface);
    return n;
}

// Keep the speaker, microphone and route distinct even on systems without a symbol font.
static void icon(cairo_t *cr, int id, int ink) {
    color(cr, ink);
    cairo_set_line_width(cr, 1.65);
    cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND);
    cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
    if (id >= 10 && id <= 14) {
        for (int i = 0; i < 4; i++) {
            color(cr, i < id - 10 ? ink : 0xc8d0dc);
            cairo_rectangle(cr, 1 + 5*i, 14 - 3*i, 3, 4 + 3*i);
            cairo_fill(cr);
        }
        return;
    }
    switch (id) {
    case 1: case 2: case 3: case 4:
        cairo_move_to(cr, 10, 1); cairo_line_to(cr, 18, 4); cairo_line_to(cr, 18, 8);
        cairo_curve_to(cr, 18, 12, 15, 16, 10, 19);
        cairo_curve_to(cr, 5, 16, 2, 12, 2, 8);
        cairo_line_to(cr, 2, 4); cairo_close_path(cr); cairo_stroke(cr);
        if (id==2) {
            cairo_move_to(cr, 6, 9); cairo_line_to(cr, 9, 12); cairo_line_to(cr, 14, 7);
        } else if (id==3) {
            cairo_move_to(cr, 10, 5); cairo_line_to(cr, 10, 10); cairo_line_to(cr, 13, 11);
        } else if (id==4) {
            cairo_arc(cr,10,8,2,G_PI,2*G_PI); cairo_stroke(cr);
            cairo_rectangle(cr,7,8,6,5); cairo_fill(cr);
        }
        break;
    case 5:
        cairo_move_to(cr,2,7); cairo_line_to(cr,6,7); cairo_line_to(cr,11,3);
        cairo_line_to(cr,11,17); cairo_line_to(cr,6,13); cairo_line_to(cr,2,13); cairo_close_path(cr);
        cairo_stroke(cr);
        cairo_arc(cr,10,10,5,-0.72,0.72); cairo_stroke(cr);
        cairo_arc(cr,10,10,8.5,-0.78,0.78);
        break;
    case 6:
        rounded(cr,(SDL_Rect){7,1,6,11}); cairo_stroke(cr);
        cairo_arc(cr,10,9,6,G_PI*0.04,G_PI*0.96);
        cairo_move_to(cr,10,15); cairo_line_to(cr,10,19);
        break;
    case 7:
        cairo_rectangle(cr,2,3,16,14);
        cairo_move_to(cr,12,3); cairo_line_to(cr,12,17);
        break;
    case 8:
        cairo_move_to(cr,4,4); cairo_line_to(cr,16,16);
        cairo_move_to(cr,4,16); cairo_line_to(cr,16,4);
        break;
    case 9:
        cairo_move_to(cr,3,10); cairo_line_to(cr,8,15); cairo_line_to(cr,17,5);
        break;
    case 15:
        cairo_rectangle(cr,2,3,16,11); cairo_move_to(cr,10,14); cairo_line_to(cr,10,17);
        cairo_move_to(cr,6,17); cairo_line_to(cr,14,17);
        break;
    case 16:
        cairo_move_to(cr,7,4); cairo_line_to(cr,13,10); cairo_line_to(cr,7,16);
        break;
    case 17:
        for (int i=0;i<3;i++) { cairo_arc(cr,4+i*6,10,1.5,0,G_PI*2); cairo_fill(cr); }
        break;
    }
    cairo_stroke(cr);
}

static void draw_cell(cairo_t *cr, const QDCell *cell) {
    SDL_Rect area=cell->rect;
    if (cell->fill) {
        if (cell->style & 32) rounded(cr, area);
        else cairo_rectangle(cr,area.x,area.y,area.w,area.h);
        color(cr,cell->fill);
        cairo_fill(cr);
    }
    if (cell->icon) {
        cairo_save(cr);
        int offset = cell->label[0] ? 9 : (area.w-20)/2;
        cairo_translate(cr,area.x+offset,area.y+(area.h-20)/2);
        icon(cr,cell->icon,cell->ink);
        cairo_restore(cr);
        area.x+=offset+26;
        area.w-=offset+26;
    } else if (!(cell->style & 1)) {
        area.x+=9;
        area.w-=9;
    }
    if (!cell->label[0]) return;
    if (!(cell->style & 1)) area.w-=9;
    const char *font=cell->style & 8 ? "Sans Bold 11" : cell->style & 4 ? "Sans 9"
        : cell->style & 2 ? "Sans Bold 10" : "Sans 10";
    text(cr,cell->label,font,cell->ink,area,(cell->style & 16) ? 2 : 1,
         (cell->style & 1) ? PANGO_ALIGN_CENTER : (cell->style & 64) ? PANGO_ALIGN_RIGHT : PANGO_ALIGN_LEFT,
         (cell->style & 256) ? PANGO_ELLIPSIZE_MIDDLE : PANGO_ELLIPSIZE_END);
}

int qd_sheet_update(SDL_Renderer *renderer, QDSheet *sheet, const QDCell *cells, int count,
                    int width, int height, int pixels_w, int pixels_h) {
    if (sheet->image) SDL_DestroyTexture(sheet->image);
    sheet->image = NULL;
    if (count < 1 || width < 1 || height < 1 || pixels_w < 1 || pixels_h < 1) return 0;
    if (!cells || count > 512) return SDL_SetError("Invalid session controls");
    SDL_Rect area={0};
    for(int i=0;i<count;i++) SDL_UnionRect(&area,&cells[i].rect,&area);
    SDL_Rect bounds={0,0,width,height};
    if (!SDL_IntersectRect(&bounds,&area,&area)) return 0;
    double sx=(double)pixels_w/width, sy=(double)pixels_h/height;
    int x=area.x*sx, y=area.y*sy;
    int w=(int)((area.x+area.w)*sx)-x, h=(int)((area.y+area.h)*sy)-y;
    if (w<1 || h<1) return 0;
    if (w>32767 || h>32767 || (long long)w*h>32000000) return SDL_SetError("Session controls too large");
    cairo_surface_t *surface=cairo_image_surface_create(CAIRO_FORMAT_ARGB32,w,h);
    if (cairo_surface_status(surface)!=CAIRO_STATUS_SUCCESS){
        cairo_surface_destroy(surface);
        return SDL_SetError("Cannot allocate session controls");
    }
    cairo_t *cr=cairo_create(surface);
    cairo_translate(cr,-x,-y);
    cairo_scale(cr,sx,sy);
    for (int i=0;i<count;i++) draw_cell(cr,&cells[i]);
    cairo_destroy(cr);
    cairo_surface_flush(surface);
    SDL_Texture *image=SDL_CreateTexture(renderer,SDL_PIXELFORMAT_ARGB8888,SDL_TEXTUREACCESS_STATIC,w,h);
    int result=-1;
    if(image){
        result=SDL_UpdateTexture(image,NULL,cairo_image_surface_get_data(surface),cairo_image_surface_get_stride(surface));
        if (!result) result=SDL_SetTextureBlendMode(image,SDL_BLENDMODE_BLEND);
        if (result) SDL_DestroyTexture(image);
        else {
            sheet->image=image;
            sheet->pixels=(SDL_Rect){x,y,w,h};
        }
    }
    cairo_surface_destroy(surface);
    return result;
}

#include "list_drawer.h"

int qd_draw_list(SDL_Renderer *renderer, const QDList *list, int first, int selected,
                 int width, int height, int output_width, int output_height) {
    if (!list || !list->count || width < 1 || height <= TOOLBAR_HEIGHT) return 0;
    int logical = MIN(width, QD_DRAWER_WIDTH);
    int pixels = logical * output_width / width;
    int top = TOOLBAR_HEIGHT * output_height / height;
    int h = output_height - top;
    if (pixels < 1 || h < 1) return 0;
    cairo_surface_t *surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, pixels, h);
    if (cairo_surface_status(surface) != CAIRO_STATUS_SUCCESS) {
        cairo_surface_destroy(surface);
        return -1;
    }
    cairo_t *cr = cairo_create(surface);
    cairo_scale(cr, (double)pixels / logical, (double)h / (height - TOOLBAR_HEIGHT));
    color(cr, 0xf9fafc);
    cairo_paint(cr);
    color(cr, 0xdce2eb);
    cairo_rectangle(cr, 0, 0, 1, height);
    cairo_rectangle(cr, 0, QD_DRAWER_HEADER - 1, logical, 1);
    cairo_fill(cr);
    text(cr, list->title, "Sans Bold 13", 0x141e30, (SDL_Rect){20, 8, logical-90, 31}, 1, PANGO_ALIGN_LEFT, PANGO_ELLIPSIZE_END);
    text(cr, list->subtitle, "Sans 10", 0x506075, (SDL_Rect){20, 39, logical-40, 38}, 2, PANGO_ALIGN_LEFT, PANGO_ELLIPSIZE_END);
    char index[48];
    SDL_snprintf(index, sizeof(index), "%d / %d", selected + 1, list->count);
    text(cr, index, "Sans 9", 0x56667c, (SDL_Rect){logical-104, 9, 85, 30}, 1, PANGO_ALIGN_RIGHT, PANGO_ELLIPSIZE_END);
    int visible = MAX(1, (height - TOOLBAR_HEIGHT - QD_DRAWER_HEADER) / QD_ROW);
    for (int n = first; n < list->count && n < first + visible; ++n) {
        int y = QD_DRAWER_HEADER + (n - first) * QD_ROW;
        QDRow row = list->rows[n];
        if (n == selected) {
            rounded(cr, (SDL_Rect){9, y + 4, logical-19, QD_ROW-6});
            color(cr, 0xe1ecff);
            cairo_fill(cr);
        }
        int right = row.detail[0] ? 116 : 0;
        text(cr, row.title, "Sans Medium 10", row.enabled ? (n==selected ? 0x1545a3 : 0x203048) : 0x808c9e,
             (SDL_Rect){21,y,logical-right-38,QD_ROW},1,PANGO_ALIGN_LEFT,PANGO_ELLIPSIZE_END);
        if (right) text(cr, row.detail, "Sans 9", row.enabled ? 0x415e88 : 0x8792a1,
                         (SDL_Rect){logical-right-22,y,right,QD_ROW},1,PANGO_ALIGN_RIGHT,PANGO_ELLIPSIZE_END);
    }
    if (list->count > visible) {
        int track = visible * QD_ROW;
        int thumb = MAX(14, track * visible / list->count);
        color(cr, 0xb8c5da);
        cairo_rectangle(cr, logical - 5,QD_DRAWER_HEADER + first * (track - thumb) / (list->count - visible),3,thumb);
        cairo_fill(cr);
    }
    cairo_destroy(cr);
    cairo_surface_flush(surface);
    SDL_Texture *texture = SDL_CreateTexture(renderer, SDL_PIXELFORMAT_ARGB8888, SDL_TEXTUREACCESS_STATIC, pixels,h);
    int result=-1;
    if (texture) {
        result=SDL_UpdateTexture(texture,NULL,cairo_image_surface_get_data(surface),cairo_image_surface_get_stride(surface));
        SDL_Rect destination = {output_width - pixels,top,pixels,h};
        if (!result) result=SDL_RenderCopy(renderer,texture,NULL,&destination);
        SDL_DestroyTexture(texture);
    }
    cairo_surface_destroy(surface);
    return result;
}
