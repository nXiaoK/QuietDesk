#include <SDL.h>
#include <stdlib.h>
#include "list_drawer.h"

#include "session_toolbar.h"
typedef struct {
    SDL_Window *window;
    SDL_Renderer *renderer;
    SDL_Texture *texture;
    int width, height, actual_pixels;
    int rows, first, cursor, sidebar;
    QDSheet sheets[4];
    int english;
    int local_click, local_x, local_y;
    int pinned, revealed;
    Uint64 hide_at;
} Window;

typedef struct {
    int kind, code, down, repeat, caps, inside, x, y;
    double nx, ny, dx, dy;
    char text[SDL_TEXTINPUTEVENT_TEXT_SIZE];
} Event;

static int wayland_renderer(void) {
    SDL_RendererInfo info;
    for (int i = 0; i < SDL_GetNumRenderDrivers(); ++i) {
        if (SDL_GetRenderDriverInfo(i, &info) == 0 && SDL_strcmp(info.name, "opengles2") == 0) return i;
    }
    return SDL_SetError("The SDL build has no OpenGL ES 2 renderer for Wayland");
}

Window *qd_window_new(void) {
    SDL_SetHint(SDL_HINT_RENDER_SCALE_QUALITY, "linear");
    SDL_SetHint(SDL_HINT_MOUSE_FOCUS_CLICKTHROUGH, "0");
    if (SDL_Init(SDL_INIT_VIDEO) < 0) return NULL;
    Uint32 flags = SDL_WINDOW_RESIZABLE | SDL_WINDOW_ALLOW_HIGHDPI;
    int renderer = -1;
    if (SDL_strcmp(SDL_GetCurrentVideoDriver(), "wayland") == 0) {
        renderer = wayland_renderer();
        if (renderer < 0) return NULL;
        // Establish EGL before SDL can try to recreate the Wayland window while dispatching input.
        SDL_GL_SetAttribute(SDL_GL_CONTEXT_PROFILE_MASK, SDL_GL_CONTEXT_PROFILE_ES);
        SDL_GL_SetAttribute(SDL_GL_CONTEXT_MAJOR_VERSION, 2);
        SDL_GL_SetAttribute(SDL_GL_CONTEXT_MINOR_VERSION, 0);
        flags |= SDL_WINDOW_OPENGL;
    }
    Window *window = calloc(1, sizeof(*window));
    if (!window) {
        SDL_OutOfMemory();
        return NULL;
    }
    window->window = SDL_CreateWindow("QuietDesk",
        SDL_WINDOWPOS_CENTERED, SDL_WINDOWPOS_CENTERED, 1120, 720, flags);
    if (window->window) {
        SDL_SetWindowMinimumSize(window->window, 850, 300);
        window->renderer = SDL_CreateRenderer(window->window, renderer, 0);
    }
    if (!window->renderer) {
        if (window->window) SDL_DestroyWindow(window->window);
        free(window);
        return NULL;
    }
    return window;
}

void qd_window_activate(Window *window) {
    SDL_RestoreWindow(window->window);
    SDL_RaiseWindow(window->window);
    // Some X11 managers only restack an already-visible SDL window.
    // This path is only entered for an explicit local Show session action.
    if (SDL_strcmp(SDL_GetCurrentVideoDriver(), "x11") == 0)
        (void)SDL_SetWindowInputFocus(window->window);
}

void qd_window_free(Window *window) {
    SDL_DestroyRenderer(window->renderer);
    SDL_DestroyWindow(window->window);
    SDL_Quit();
    free(window);
}

const char *qd_error(void) { return SDL_GetError(); }
const char *qd_backend(void) { return SDL_GetCurrentVideoDriver(); }
void qd_size(Window *window, int *w, int *h) { SDL_GetWindowSize(window->window,w,h); }
void qd_language(Window *window, int english) { window->english=english; }
int qd_fullscreen(Window *window,int enable){
    return SDL_SetWindowFullscreen(window->window, enable ? SDL_WINDOW_FULLSCREEN_DESKTOP : 0);
}
int qd_sheet(Window *window,int index,const QDCell *cells,int count){
    int w,h,pw,ph;
    if(index<0||index>=4) return -1;
    qd_size(window,&w,&h);
    if (SDL_GetRendererOutputSize(window->renderer,&pw,&ph)<0) return -1;
    return qd_sheet_update(window->renderer,&window->sheets[index],cells,count,w,h,pw,ph);
}
void qd_zoom(Window *window) { window->actual_pixels = !window->actual_pixels; }

static int floating_toolbar(Window *window) {
    return !window->pinned && (SDL_GetWindowFlags(window->window) & SDL_WINDOW_FULLSCREEN);
}

// Only a pinned bar reserves picture space. A temporary reveal must not
// rescale the image or move the remote coordinates under the pointer.
int qd_toolbar(Window *window, int pinned, int panel_open) {
    int was_visible = window->revealed;
    int changed = window->pinned != pinned;
    window->pinned = pinned;
    if (!floating_toolbar(window)) {
        window->revealed = 1;
        window->hide_at = 0;
    } else {
        int y = -1;
        Uint32 buttons = SDL_GetMouseState(NULL, &y);
        Uint64 now = SDL_GetTicks64();
        int hover = SDL_GetMouseFocus() == window->window && y >= 0 &&
            ((y < 4 && !buttons) || (window->revealed && y < QD_TOOLBAR_HEIGHT));
        if (panel_open || window->rows || hover) window->hide_at = now + 750;
        window->revealed = now < window->hide_at;
    }
    return changed || was_visible != window->revealed;
}

static int toolbar_pixels(Window *window, int output_height) {
    if (floating_toolbar(window)) return 0;
    int height;
    SDL_GetWindowSize(window->window, NULL, &height);
    return height > 0 ? QD_TOOLBAR_HEIGHT * output_height / height : 0;
}

static int picture_width(Window *window,int width) {
    int logical;
    SDL_GetWindowSize(window->window,&logical,NULL);
    return logical>0 ? (int)((long long)width * SDL_max(0,logical-window->sidebar) / logical) : 0;
}

static SDL_Rect viewport(Window *window, int width, int height) {
    width=picture_width(window,width);
    int top = toolbar_pixels(window, height);
    height -= top;
    if (!window->texture || width <= 0 || height <= 0) return (SDL_Rect){0};
    double scale = SDL_min((double)width / window->width, (double)height / window->height);
    if (window->actual_pixels) scale = 1.0;
    int w = SDL_max(1, (int)(window->width * scale));
    int h = SDL_max(1, (int)(window->height * scale));
    return (SDL_Rect){(width - w) / 2, top + (height - h) / 2, w, h};
}

int qd_window_upload(Window *window, const unsigned char *pixels, int width, int height, int stride) {
    if (!window->texture || window->width != width || window->height != height) {
        if (window->texture) SDL_DestroyTexture(window->texture);
        window->texture = SDL_CreateTexture(window->renderer, SDL_PIXELFORMAT_RGBA32,
                                              SDL_TEXTUREACCESS_STREAMING, width, height);
        if (!window->texture) return -1;
        window->width = width;
        window->height = height;
    }
    return SDL_UpdateTexture(window->texture, NULL, pixels, stride);
}

static int list_capacity(int height) {
    return SDL_max(1, (height - QD_TOOLBAR_HEIGHT - QD_DRAWER_HEADER) / QD_ROW);
}
static void list_move(Window *window, int index, int visible) {
    window->cursor = SDL_clamp(index, 0, window->rows - 1);
    window->first = SDL_clamp(window->first, SDL_max(0,window->cursor-visible+1), window->cursor);
    window->first = SDL_min(window->first, SDL_max(0,window->rows-visible));
}

typedef struct {Uint16 x,y,local;} Dot;
int qd_window_draw(Window *window, int sidebar, const QDList *list,const Dot *dots,int count_dots) {
    window->sidebar = list && list->count ? QD_DRAWER_WIDTH : sidebar;
    int width, height;
    if (SDL_GetRendererOutputSize(window->renderer, &width, &height) < 0) return -1;
    SDL_Rect rect = viewport(window, width, height);
    SDL_SetRenderDrawColor(window->renderer, 17, 20, 26, 255);
    if (SDL_RenderClear(window->renderer) < 0) return -1;
    if (window->texture && rect.w>0 && rect.h>0) {
        int top=toolbar_pixels(window,height);
        SDL_Rect clip={0,top,picture_width(window,width),height-top};
        if (SDL_RenderSetClipRect(window->renderer,&clip)<0) return -1;
        if (SDL_RenderCopy(window->renderer, window->texture, NULL, &rect) < 0) return -1;
        // The local pen and the peer's marks have separate lifetimes.
        if (dots && count_dots>0 && count_dots<=8192){
            SDL_Rect marks[4096];
            for(int layer=0;layer<2;layer++){
                int used=0;
                for(int i=0;i<count_dots && used<4096;i++){
                    if(dots[i].local!=layer) continue;
                    const int x=rect.x+(rect.w-1)*dots[i].x/10000;
                    const int y=rect.y+(rect.h-1)*dots[i].y/10000;
                    marks[used++]=(SDL_Rect){x-3,y-3,7,7};
                }
                if(!used) continue;
                if(layer) SDL_SetRenderDrawColor(window->renderer,45,215,252,255);
                else SDL_SetRenderDrawColor(window->renderer,252,92,36,255);
                if (SDL_RenderFillRects(window->renderer,marks,used)<0) return -1;
            }
        }
        if (SDL_RenderSetClipRect(window->renderer,NULL)<0) return -1;
    }
    int logical_width, logical_height;
    SDL_GetWindowSize(window->window, &logical_width, &logical_height);
    for (int i=0;i<4;i++) {
        if (i == 0 && !window->revealed && !(list && list->count)) continue;
        QDSheet *sheet=&window->sheets[i];
        if (sheet->image && SDL_RenderCopy(window->renderer,sheet->image,NULL,&sheet->pixels)<0) return -1;
    }
    int count = list ? list->count : 0;
    if (window->rows != count) window->cursor = window->first = 0;
    window->rows = count;
    if (count > 0) {
        list_move(window, window->cursor, list_capacity(logical_height));
        if (qd_draw_list(window->renderer, list, window->first, window->cursor,
                         logical_width, logical_height, width, height) < 0) return -1;
    }
    SDL_RenderPresent(window->renderer);
    return 0;
}

void qd_window_clear(Window *window) {
    if (window->texture) SDL_DestroyTexture(window->texture);
    window->texture = NULL;
}

static void pointer(Window *window, Event *event, int x, int y) {
    int logical_w, logical_h, output_w, output_h;
    SDL_GetWindowSize(window->window, &logical_w, &logical_h);
    if (logical_w <= 0 || logical_h <= 0 ||
        SDL_GetRendererOutputSize(window->renderer, &output_w, &output_h) < 0) return;
    SDL_Rect rect = viewport(window, output_w, output_h);
    event->x = x;
    event->y = y;
    if (rect.w <= 0 || rect.h <= 0) return;
    event->nx = (x * ((double)output_w / logical_w) - rect.x) / rect.w;
    event->ny = (y * ((double)output_h / logical_h) - rect.y) / rect.h;
    event->inside = y >= (window->revealed ? QD_TOOLBAR_HEIGHT : 4) && x < logical_w - window->sidebar && event->nx >= 0 && event->nx < 1 &&
                    event->ny >= 0 && event->ny < 1;
}

// SDL identifies USB positions. The shared input translator expects PC set-1 positions.
#define EXT(code) (0x100 | (code))
#define VIRTUAL(key) (0x10000 | (key))
static const int pc_scans[SDL_NUM_SCANCODES] = {
    [SDL_SCANCODE_A]=0x1e,[SDL_SCANCODE_B]=0x30,[SDL_SCANCODE_C]=0x2e,[SDL_SCANCODE_D]=0x20,
    [SDL_SCANCODE_E]=0x12,[SDL_SCANCODE_F]=0x21,[SDL_SCANCODE_G]=0x22,[SDL_SCANCODE_H]=0x23,
    [SDL_SCANCODE_I]=0x17,[SDL_SCANCODE_J]=0x24,[SDL_SCANCODE_K]=0x25,[SDL_SCANCODE_L]=0x26,
    [SDL_SCANCODE_M]=0x32,[SDL_SCANCODE_N]=0x31,[SDL_SCANCODE_O]=0x18,[SDL_SCANCODE_P]=0x19,
    [SDL_SCANCODE_Q]=0x10,[SDL_SCANCODE_R]=0x13,[SDL_SCANCODE_S]=0x1f,[SDL_SCANCODE_T]=0x14,
    [SDL_SCANCODE_U]=0x16,[SDL_SCANCODE_V]=0x2f,[SDL_SCANCODE_W]=0x11,[SDL_SCANCODE_X]=0x2d,
    [SDL_SCANCODE_Y]=0x15,[SDL_SCANCODE_Z]=0x2c,
    [SDL_SCANCODE_1]=0x02,[SDL_SCANCODE_2]=0x03,[SDL_SCANCODE_3]=0x04,[SDL_SCANCODE_4]=0x05,
    [SDL_SCANCODE_5]=0x06,[SDL_SCANCODE_6]=0x07,[SDL_SCANCODE_7]=0x08,[SDL_SCANCODE_8]=0x09,
    [SDL_SCANCODE_9]=0x0a,[SDL_SCANCODE_0]=0x0b,
    [SDL_SCANCODE_RETURN]=0x1c,[SDL_SCANCODE_ESCAPE]=0x01,[SDL_SCANCODE_BACKSPACE]=0x0e,
    [SDL_SCANCODE_TAB]=0x0f,[SDL_SCANCODE_SPACE]=0x39,[SDL_SCANCODE_MINUS]=0x0c,
    [SDL_SCANCODE_EQUALS]=0x0d,[SDL_SCANCODE_LEFTBRACKET]=0x1a,[SDL_SCANCODE_RIGHTBRACKET]=0x1b,
    [SDL_SCANCODE_BACKSLASH]=0x2b,[SDL_SCANCODE_NONUSBACKSLASH]=0x56,[SDL_SCANCODE_SEMICOLON]=0x27,
    [SDL_SCANCODE_APOSTROPHE]=0x28,[SDL_SCANCODE_GRAVE]=0x29,[SDL_SCANCODE_COMMA]=0x33,
    [SDL_SCANCODE_PERIOD]=0x34,[SDL_SCANCODE_SLASH]=0x35,[SDL_SCANCODE_CAPSLOCK]=0x3a,
    [SDL_SCANCODE_F1]=0x3b,[SDL_SCANCODE_F2]=0x3c,[SDL_SCANCODE_F3]=0x3d,[SDL_SCANCODE_F4]=0x3e,
    [SDL_SCANCODE_F5]=0x3f,[SDL_SCANCODE_F6]=0x40,[SDL_SCANCODE_F7]=0x41,[SDL_SCANCODE_F8]=0x42,
    [SDL_SCANCODE_F9]=0x43,[SDL_SCANCODE_F10]=0x44,[SDL_SCANCODE_F11]=0x57,[SDL_SCANCODE_F12]=0x58,
    [SDL_SCANCODE_PRINTSCREEN]=VIRTUAL(0x2c),[SDL_SCANCODE_SCROLLLOCK]=0x46,[SDL_SCANCODE_PAUSE]=VIRTUAL(0x13),
    [SDL_SCANCODE_INSERT]=EXT(0x52),[SDL_SCANCODE_HOME]=EXT(0x47),[SDL_SCANCODE_PAGEUP]=EXT(0x49),
    [SDL_SCANCODE_DELETE]=EXT(0x53),[SDL_SCANCODE_END]=EXT(0x4f),[SDL_SCANCODE_PAGEDOWN]=EXT(0x51),
    [SDL_SCANCODE_RIGHT]=EXT(0x4d),[SDL_SCANCODE_LEFT]=EXT(0x4b),[SDL_SCANCODE_DOWN]=EXT(0x50),
    [SDL_SCANCODE_UP]=EXT(0x48),[SDL_SCANCODE_NUMLOCKCLEAR]=0x45,[SDL_SCANCODE_KP_DIVIDE]=EXT(0x35),
    [SDL_SCANCODE_KP_MULTIPLY]=0x37,[SDL_SCANCODE_KP_MINUS]=0x4a,[SDL_SCANCODE_KP_PLUS]=0x4e,
    [SDL_SCANCODE_KP_ENTER]=EXT(0x1c),[SDL_SCANCODE_KP_1]=0x4f,[SDL_SCANCODE_KP_2]=0x50,
    [SDL_SCANCODE_KP_3]=0x51,[SDL_SCANCODE_KP_4]=0x4b,[SDL_SCANCODE_KP_5]=0x4c,
    [SDL_SCANCODE_KP_6]=0x4d,[SDL_SCANCODE_KP_7]=0x47,[SDL_SCANCODE_KP_8]=0x48,
    [SDL_SCANCODE_KP_9]=0x49,[SDL_SCANCODE_KP_0]=0x52,[SDL_SCANCODE_KP_PERIOD]=0x53,
    [SDL_SCANCODE_LCTRL]=0x1d,[SDL_SCANCODE_LSHIFT]=0x2a,[SDL_SCANCODE_LALT]=0x38,
    [SDL_SCANCODE_LGUI]=EXT(0x5b),[SDL_SCANCODE_RCTRL]=EXT(0x1d),[SDL_SCANCODE_RSHIFT]=0x36,
    [SDL_SCANCODE_RALT]=EXT(0x38),[SDL_SCANCODE_RGUI]=EXT(0x5c),
};

int qd_window_poll(Window *window, Event *event, int capabilities) {
    // Text that follows a forwarded key press is that key's own character. Text that arrives
    // on its own was composed by an input method, whose key presses never reach this window.
    static int key_text;
    SDL_Event input;
    while (SDL_PollEvent(&input)) {
        *event = (Event){0};
        if (window->rows) {
            int width, height;
            SDL_GetWindowSize(window->window, &width, &height);
            int visible = list_capacity(height);
            int y = input.button.y - QD_TOOLBAR_HEIGHT - QD_DRAWER_HEADER;
            if (input.type == SDL_MOUSEBUTTONDOWN && input.button.y >= QD_TOOLBAR_HEIGHT) {
                if (input.button.button != SDL_BUTTON_LEFT) continue;
                if (input.button.x < width - QD_DRAWER_WIDTH) {
                    event->kind = 12;
                    event->code = -1;
                    return 1;
                }
                if (y < 0 || y / QD_ROW >= visible || y / QD_ROW + window->first >= window->rows) continue;
                event->kind = 12;
                event->code = y / QD_ROW + window->first;
                return 1;
            }
            if (input.type == SDL_MOUSEWHEEL) {
                int direction = input.wheel.direction == SDL_MOUSEWHEEL_FLIPPED ? -1 : 1;
                list_move(window, window->cursor - SDL_clamp(input.wheel.y,-4,4) * direction,visible);
                event->kind = 8;
                return 1;
            }
            if (input.type == SDL_MOUSEMOTION && input.motion.x >= width - QD_DRAWER_WIDTH) {
                y = input.motion.y - QD_TOOLBAR_HEIGHT - QD_DRAWER_HEADER;
                if (y < 0 || y / QD_ROW >= visible) continue;
                int index = window->first + y / QD_ROW;
                if (index == window->cursor || index >= window->rows) continue;
                window->cursor = index;
                event->kind = 8;
                return 1;
            }
            if (input.type == SDL_KEYDOWN) {
                int destination = window->cursor;
                switch (input.key.keysym.sym) {
                    case SDLK_UP: destination--; break;
                    case SDLK_DOWN: destination++; break;
                    case SDLK_PAGEUP: destination -= visible; break;
                    case SDLK_PAGEDOWN: destination += visible; break;
                    case SDLK_HOME: destination = 0; break;
                    case SDLK_END: destination = window->rows - 1; break;
                    case SDLK_ESCAPE: event->kind=12; event->code=-1; return 1;
                    case SDLK_RETURN:
                    case SDLK_KP_ENTER:
                        if (input.key.repeat) continue;
                        event->kind=12; event->code=window->cursor; return 1;
                    default: continue;
                }
                list_move(window, destination, visible);
                event->kind = 8;
                return 1;
            }
            if (input.type == SDL_TEXTINPUT || input.type == SDL_KEYUP || input.type == SDL_MOUSEBUTTONUP) continue;
        }
        // With a panel open keyboard and text events are always local, including
        // key-up and IME result messages queued during a change of focus.
        if ((capabilities & 128) && !(capabilities & 32)) {
            if (input.type==SDL_KEYDOWN && input.key.keysym.sym==SDLK_ESCAPE){
                event->kind=16;
                return 1;
            }
            if (input.type==SDL_KEYDOWN || input.type==SDL_KEYUP || input.type==SDL_TEXTINPUT) continue;
        }
        if (capabilities & 32) {
            if ((capabilities & 64) && input.type==SDL_TEXTINPUT) {
                event->kind=15;
                memcpy(event->text,input.text.text,sizeof(event->text));
                event->text[sizeof(event->text)-1]=0;
                return 1;
            }
            if (input.type == SDL_KEYDOWN) {
                SDL_Keycode key=input.key.keysym.sym;
                if((capabilities & 64) && (key==SDLK_BACKSPACE || key==SDLK_RETURN || key==SDLK_KP_ENTER)) {
                    if(key!=SDLK_BACKSPACE && input.key.repeat) continue;
                    event->kind=15;
                    event->code=key==SDLK_BACKSPACE?1:2;
                    return 1;
                }
                event->kind=14;
                switch (key) {
                case SDLK_LEFT: event->code=5;break;
                case SDLK_RIGHT: event->code=6;break;
                case SDLK_ESCAPE: event->code=4; break;
                case SDLK_UP: event->code=1; break;
                case SDLK_DOWN: event->code=2; break;
                case SDLK_TAB: event->code=(input.key.keysym.mod & KMOD_SHIFT) ? 1 : 2; break;
                case SDLK_KP_ENTER: case SDLK_RETURN: if(input.key.repeat) continue; event->code=3;break;
                default: continue;
                }
                return 1;
            }
            if(input.type==SDL_KEYUP || input.type==SDL_TEXTINPUT || input.type==SDL_MOUSEBUTTONUP || input.type==SDL_MOUSEMOTION) continue;
            if(input.type==SDL_MOUSEWHEEL) {
                event->kind=14;
                event->code=(input.wheel.y>0) != (input.wheel.direction==SDL_MOUSEWHEEL_FLIPPED) ? 7 : 8;
                if (input.wheel.y!=0) return 1;
                continue;
            }
        }
        switch (input.type) {
        case SDL_QUIT:
            event->kind = 1;
            break;
        case SDL_WINDOWEVENT:
            if (input.window.event == SDL_WINDOWEVENT_CLOSE) event->kind = 1;
            if (input.window.event == SDL_WINDOWEVENT_FOCUS_LOST) event->kind = 2;
            if (input.window.event == SDL_WINDOWEVENT_FOCUS_GAINED) event->kind = 9;
            if (input.window.event == SDL_WINDOWEVENT_SIZE_CHANGED ||
                input.window.event == SDL_WINDOWEVENT_DISPLAY_CHANGED ||
                input.window.event == SDL_WINDOWEVENT_EXPOSED) event->kind = 8;
            break;
        case SDL_RENDER_DEVICE_RESET:
        case SDL_RENDER_TARGETS_RESET:
            event->kind = 10;
            break;
        case SDL_KEYDOWN:
        case SDL_KEYUP: {
            SDL_Keysym key = input.key.keysym;
            if ((capabilities & 16) && (key.mod & KMOD_CTRL) && (key.mod & KMOD_ALT)
                && (key.mod & KMOD_SHIFT) && key.scancode == SDL_SCANCODE_0) {
                if (input.type == SDL_KEYDOWN && !input.key.repeat) { event->kind = 7; event->code = 10; }
                break;
            }
            if ((key.mod & KMOD_CTRL) && (key.mod & KMOD_ALT) && (key.mod & KMOD_SHIFT) &&
                key.scancode >= SDL_SCANCODE_1 && key.scancode <= ((capabilities & 4) ? SDL_SCANCODE_8 : SDL_SCANCODE_6)) {
                if (input.type == SDL_KEYDOWN && !input.key.repeat) {
                    event->kind = 7;
                    event->code = key.scancode - SDL_SCANCODE_1 + 1;
                }
                break;
            }
            if (input.type == SDL_KEYUP) key_text = 0;
            if ((unsigned)key.scancode < SDL_NUM_SCANCODES && pc_scans[key.scancode]) {
                if (input.type == SDL_KEYDOWN) key_text = 1;
                event->kind = 3;
                event->code = pc_scans[key.scancode];
                event->down = input.type == SDL_KEYDOWN;
                event->repeat = input.key.repeat;
                event->caps = (key.mod & KMOD_CAPS) != 0;
            }
            break;
        }
        case SDL_TEXTINPUT:
            if (!key_text) {
                event->kind = 11;
                memcpy(event->text, input.text.text, sizeof event->text);
                event->text[sizeof event->text - 1] = 0;
            }
            key_text = 0;
            break;
        case SDL_MOUSEMOTION:
            // SDL can re-issue the menu click coordinate as motion on a
            // full-screen resize, after the local panel has disappeared.
            if(window->local_click && input.motion.x==window->local_x && input.motion.y==window->local_y) continue;
            window->local_click=0;
            event->kind = 4;
            pointer(window, event, input.motion.x, input.motion.y);
            break;
        case SDL_MOUSEBUTTONDOWN:
        case SDL_MOUSEBUTTONUP:
            if (input.type == SDL_MOUSEBUTTONDOWN && ((window->revealed && input.button.y < QD_TOOLBAR_HEIGHT) || (capabilities & 32))) {
                key_text=0;
                if (input.button.button!=SDL_BUTTON_LEFT) continue;
                window->local_click=1;
                window->local_x=input.button.x;
                window->local_y=input.button.y;
                event->kind=13;
                event->x=input.button.x;
                event->y=input.button.y;
                return 1;
            }
            if(input.type==SDL_MOUSEBUTTONDOWN) window->local_click=0;
            switch (input.button.button) {
            case SDL_BUTTON_LEFT: event->code = 0; break;
            case SDL_BUTTON_RIGHT: event->code = 1; break;
            case SDL_BUTTON_MIDDLE: event->code = 2; break;
            case SDL_BUTTON_X1: event->code = 3; break;
            case SDL_BUTTON_X2: event->code = 4; break;
            default: continue;
            }
            event->kind = 5;
            event->down = input.type == SDL_MOUSEBUTTONDOWN;
            pointer(window, event, input.button.x, input.button.y);
            break;
        case SDL_MOUSEWHEEL: {
            int direction = input.wheel.direction == SDL_MOUSEWHEEL_FLIPPED ? -1 : 1;
            event->kind = 6;
            pointer(window, event, input.wheel.mouseX, input.wheel.mouseY);
            event->dx = input.wheel.preciseX * direction;
            event->dy = input.wheel.preciseY * direction;
            break;
        }
        }
        if (event->kind) return 1;
    }
    return 0;
}

int qd_dialog(Window *window, const char *title, const char *message, const char *action) {
    SDL_MessageBoxButtonData buttons[] = {
        {SDL_MESSAGEBOX_BUTTON_RETURNKEY_DEFAULT | SDL_MESSAGEBOX_BUTTON_ESCAPEKEY_DEFAULT, 0, window->english ? (action ? "Cancel" : "Close") : (action ? "取消" : "关闭")},
        {0, 1, action},
    };
    SDL_MessageBoxData box = {SDL_MESSAGEBOX_INFORMATION, window->window, title, message,
                              action ? 2 : 1, buttons, NULL};
    int selected = -1;
    if (SDL_ShowMessageBox(&box, &selected) < 0) return -1;
    return selected == 1;
}

char *qd_clipboard_read(void) {
    SDL_PumpEvents();
    return SDL_GetClipboardText();
}
int qd_clipboard_write(const char *text) {
    SDL_PumpEvents();
    return SDL_SetClipboardText(text);
}
void qd_string_free(char *text) { SDL_free(text); }

const char *qd_audio_backend(void) {
    if (SDL_InitSubSystem(SDL_INIT_AUDIO) < 0) return NULL;
    return SDL_GetCurrentAudioDriver();
}

char *qd_audio_choose(Window *window, int *selected) {
    int devices = SDL_GetNumAudioDevices(0);
    int offset = 0;
    while (1) {
        SDL_MessageBoxButtonData buttons[8] = {
            {SDL_MESSAGEBOX_BUTTON_RETURNKEY_DEFAULT | SDL_MESSAGEBOX_BUTTON_ESCAPEKEY_DEFAULT, 0, window->english ? "Cancel" : "取消"},
            {0, 1, window->english ? "System default" : "系统默认"},
        };
        char *names[5] = {0};
        int count = 2;
        while (offset < devices && count < 7) {
            const char *name = SDL_GetAudioDeviceName(offset++, 0);
            if (name && (names[count - 2] = SDL_strdup(name))) {
                buttons[count] = (SDL_MessageBoxButtonData){0, count, names[count - 2]};
                ++count;
            }
        }
        int button_count = count;
        if (offset < devices) buttons[button_count++] = (SDL_MessageBoxButtonData){0, 8, window->english ? "More devices" : "更多输出"};
        SDL_MessageBoxData box = {SDL_MESSAGEBOX_INFORMATION, window->window, window->english ? "Audio output" : "声音输出",
                                  window->english ? "Choose a device for remote sound." : "请选择播放远端声音的设备。", button_count, buttons, NULL};
        *selected = 0;
        if (SDL_ShowMessageBox(&box, selected) < 0) *selected = -1;
        char *choice = NULL;
        if (*selected >= 2 && *selected < count) {
            choice = names[*selected - 2];
            names[*selected - 2] = NULL;
        }
        for (int i = 0; i < count - 2; ++i) SDL_free(names[i]);
        if (*selected != 8) return choice;
    }
}

unsigned qd_audio_open(const char *device) {
    SDL_AudioSpec want = {0};
    want.freq = 48000;
    want.format = AUDIO_F32SYS;
    want.channels = 2;
    want.samples = 960;
    SDL_AudioDeviceID id = SDL_OpenAudioDevice(device, 0, &want, NULL, 0);
    if (id) SDL_PauseAudioDevice(id, 0);
    return id;
}

void qd_audio_close(unsigned device) { SDL_CloseAudioDevice(device); }
void qd_audio_clear(unsigned device) { SDL_ClearQueuedAudio(device); }
int qd_audio_periods(unsigned device) {
    return SDL_GetAudioDeviceStatus(device) == SDL_AUDIO_STOPPED ? -1 :
        (int)(SDL_GetQueuedAudioSize(device) / (960 * 2 * sizeof(float)));
}
int qd_audio_write(unsigned device, const float *samples, unsigned count) {
    return SDL_QueueAudio(device, samples, count * sizeof(float));
}
