#include <libavcodec/avcodec.h>
#include <libavutil/opt.h>
#include <libswscale/swscale.h>
#include <fcntl.h>
#include <pthread.h>
#include <sys/stat.h>
#include <stdio.h>
#include <systemd/sd-bus.h>
#include <systemd/sd-login.h>
#include <unistd.h>
#include <xcb/xcb.h>
#include <xcb/xtest.h>
#include <stdint.h>
#include <stdlib.h>
#include <gdk-pixbuf/gdk-pixbuf.h>
#include <string.h>

typedef struct {
    char *id, *path;
    sd_bus *bus;
    int interrupted;
} Login;

void qd_login_free(Login *login) {
    if (!login) return;
    sd_bus_unref(login->bus);
    free(login->path);
    free(login->id);
    free(login);
}

static int session_changed(sd_bus_message *message, void *data, sd_bus_error *error) {
    (void)error;
    Login *login = data;
    if (sd_bus_message_is_signal(message, "org.freedesktop.login1.Session", "Lock")) {
        login->interrupted = 3;
        return 0;
    }
    const char *interface;
    if (sd_bus_message_read(message, "s", &interface) <= 0 ||
        strcmp(interface, "org.freedesktop.login1.Session")) return 0;
    if (sd_bus_message_enter_container(message, 'a', "{sv}") <= 0) return 0;
    while (sd_bus_message_enter_container(message, 'e', "sv") > 0) {
        const char *key;
        int value;
        if (sd_bus_message_read(message, "s", &key) <= 0) break;
        if ((!strcmp(key, "Active") || !strcmp(key, "LockedHint")) &&
            sd_bus_message_enter_container(message, 'v', "b") > 0) {
            if (sd_bus_message_read(message, "b", &value) <= 0) break;
            if (!strcmp(key, "LockedHint") && value) login->interrupted = 3;
            if (!strcmp(key, "Active") && !value) login->interrupted = 2;
            if (sd_bus_message_exit_container(message) < 0) break;
        } else if (sd_bus_message_skip(message, "v") < 0) break;
        if (sd_bus_message_exit_container(message) < 0) break;
    }
    return 0;
}

// 0 = available, 1 = session gone, 2 = inactive, 3 = locked, 4 = cannot verify.
int qd_login_status(Login *login) {
    for (int i = 0; i < 32 && !login->interrupted; ++i) {
        int pending = sd_bus_process(login->bus, NULL);
        if (pending < 0) return 4;
        if (!pending) break;
    }
    if (login->interrupted) return login->interrupted;
    char *state = NULL;
    if (sd_session_get_state(login->id, &state) < 0) return 1;
    int available = !strcmp(state, "active") ? 0 : !strcmp(state, "closing") ? 1 : 2;
    free(state);
    if (available) return available;
    int locked;
    int rc = sd_bus_get_property_trivial(login->bus, "org.freedesktop.login1",
        login->path, "org.freedesktop.login1.Session", "LockedHint", NULL, 'b', &locked);
    if (rc < 0) return 4;
    return locked ? 3 : 0;
}

// The graphical session shown on the first seat: 0 = X11, 1 = none, 2 = not X11.
int qd_seat_session(char *id, size_t id_size, char *display, size_t display_size, uint32_t *uid) {
    char *session = NULL, *type = NULL, *registered = NULL;
    uid_t owner = 0;
    int result = 1;
    display[0] = '\0';
    if (sd_seat_get_active("seat0", &session, &owner) >= 0 && session
        && strlen(session) < id_size && sd_session_get_type(session, &type) >= 0) {
        if (!strcmp(type, "x11")) {
            result = 0;
            strcpy(id, session);
            *uid = owner;
            if (sd_session_get_display(session, &registered) >= 0 && registered
                && strlen(registered) < display_size) strcpy(display, registered);
        } else if (!strcmp(type, "wayland") || !strcmp(type, "mir")) {
            result = 2;
        }
    }
    free(registered);
    free(type);
    free(session);
    return result;
}

int qd_pid_in_session(int pid, const char *id) {
    char *session = NULL;
    int matches = sd_pid_get_session(pid, &session) >= 0 && !strcmp(session, id);
    free(session);
    return matches;
}

static int matches_display(const char *id, const char *display) {
    char *type = NULL, *registered = NULL;
    uid_t uid;
    int matches = sd_session_get_uid(id, &uid) >= 0 && uid == getuid()
        && sd_session_is_remote(id) == 0
        && sd_session_get_type(id, &type) >= 0
        && (display ? sd_session_is_active(id) > 0 && !strcmp(type, "x11")
            && sd_session_get_display(id, &registered) >= 0 && !strcmp(registered, display)
            : !strcmp(type, "wayland"));
    free(registered);
    free(type);
    return matches;
}

static char *login_for_display(const char *display) {
    char *id = NULL;
    if (display && sd_pid_get_session(0, &id) >= 0) {
        if (matches_display(id, display)) return id;
        free(id);
        return NULL;
    }

    // Launchers in the same user's systemd app scope may have no PID session.
    char **sessions = NULL;
    int count = sd_uid_get_sessions(getuid(), display != NULL, &sessions);
    int matches = 0;
    for (int i = 0; i < count; ++i) {
        if (matches_display(sessions[i], display) && ++matches == 1)
            id = strdup(sessions[i]);
        free(sessions[i]);
    }
    free(sessions);
    if (matches == 1) {
        char *process_session = NULL;
        int has_session = sd_pid_get_session(0, &process_session) >= 0;
        int expected = !has_session || !strcmp(process_session, id);
        free(process_session);
        if (expected) return id;
    }
    free(id);
    return NULL;
}

Login *qd_login_open(int wayland) {
    if (!getuid() || getuid() != geteuid()) return NULL;
    const char *display = wayland ? NULL : getenv("DISPLAY");
    if (!wayland && (!display || display[0] != ':' || !display[1] ||
        display[1 + strspn(display + 1, "0123456789")] != '\0')) return NULL;

    Login *login = calloc(1, sizeof(*login));
    if (!login) return NULL;
    sd_bus_message *reply = NULL;
    const char *path = NULL;
    login->id = login_for_display(display);
    int valid = login->id
        && sd_bus_new(&login->bus) >= 0
        && sd_bus_set_address(login->bus, "unix:path=/run/dbus/system_bus_socket") >= 0
        && sd_bus_set_bus_client(login->bus, 1) >= 0
        && sd_bus_start(login->bus) >= 0
        && sd_bus_set_method_call_timeout(login->bus, 250000) >= 0
        && sd_bus_call_method(login->bus, "org.freedesktop.login1", "/org/freedesktop/login1",
            "org.freedesktop.login1.Manager", "GetSession", NULL, &reply, "s", login->id) >= 0
        && sd_bus_message_read(reply, "o", &path) > 0
        && (login->path = strdup(path))
        && (!wayland || (sd_bus_match_signal(login->bus, NULL, "org.freedesktop.login1", path,
                "org.freedesktop.login1.Session", "Lock", session_changed, login) >= 0
            && sd_bus_match_signal(login->bus, NULL, "org.freedesktop.login1", path,
                "org.freedesktop.DBus.Properties", "PropertiesChanged", session_changed, login) >= 0))
        && qd_login_status(login) == 0;
    sd_bus_message_unref(reply);
    if (valid) return login;
    qd_login_free(login);
    return NULL;
}

typedef struct {
    xcb_connection_t *connection;
    xcb_window_t root;
    int control;
} Screen;

void qd_screen_free(Screen *screen) {
    if (!screen) return;
    xcb_disconnect(screen->connection);
    free(screen);
}

// The unattended service runs outside any login and names the display and cookie file to use.
static pthread_mutex_t target_lock = PTHREAD_MUTEX_INITIALIZER;
static char *target_display, *target_authority;

void qd_screen_target(const char *display, const char *authority) {
    pthread_mutex_lock(&target_lock);
    free(target_display);
    free(target_authority);
    target_display = display ? strdup(display) : NULL;
    target_authority = display && authority && authority[0] ? strdup(authority) : NULL;
    pthread_mutex_unlock(&target_lock);
}

// Reads one length-prefixed Xauthority field. Returns 0 at the end of the file or on damage.
static int authority_field(FILE *file, char *field, uint16_t *length) {
    uint8_t size[2];
    if (fread(size, 1, 2, file) != 2) return 0;
    *length = (uint16_t)(size[0] << 8 | size[1]);
    if (*length > 255) return 0;
    return fread(field, 1, *length, file) == *length;
}

// The MIT cookie for a display number, preferring an entry that names the number.
static int authority_cookie(const char *path, const char *number, char *cookie, uint16_t *length) {
    // The path comes from another process, so anything but a regular file is refused unopened.
    int descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOCTTY);
    struct stat status;
    if (descriptor < 0 || fstat(descriptor, &status) || !S_ISREG(status.st_mode)) {
        if (descriptor >= 0) close(descriptor);
        return 0;
    }
    FILE *file = fdopen(descriptor, "rb");
    if (!file) {
        close(descriptor);
        return 0;
    }
    int found = 0;
    uint8_t family[2];
    while (found < 2 && fread(family, 1, 2, file) == 2) {
        char address[256], display[256], name[256], data[256];
        uint16_t address_length, display_length, name_length, data_length;
        if (!authority_field(file, address, &address_length)
            || !authority_field(file, display, &display_length)
            || !authority_field(file, name, &name_length)
            || !authority_field(file, data, &data_length)) break;
        if (name_length != 18 || memcmp(name, "MIT-MAGIC-COOKIE-1", 18)) continue;
        int exact = display_length == strlen(number) && !memcmp(display, number, display_length);
        if (!exact && (display_length || found)) continue;
        memcpy(cookie, data, data_length);
        *length = data_length;
        found = exact ? 2 : 1;
    }
    fclose(file);
    return found;
}

static xcb_connection_t *connect_target(int *number) {
    pthread_mutex_lock(&target_lock);
    char *display = target_display ? strdup(target_display) : NULL;
    char *authority = target_authority ? strdup(target_authority) : NULL;
    pthread_mutex_unlock(&target_lock);
    xcb_connection_t *connection = NULL;
    char cookie[256];
    uint16_t length = 0;
    char name[] = "MIT-MAGIC-COOKIE-1";
    if (display && authority) {
        char digits[16] = "";
        size_t count = display[0] == ':' ? strspn(display + 1, "0123456789") : 0;
        if (count && count < sizeof(digits)) memcpy(digits, display + 1, count);
        if (authority_cookie(authority, digits, cookie, &length)) {
            xcb_auth_info_t auth = {18, name, length, cookie};
            connection = xcb_connect_to_display_with_auth_info(display, &auth, number);
        }
    }
    if (!connection) connection = xcb_connect(display, number);
    free(display);
    free(authority);
    return connection;
}

Screen *qd_screen_open(void) {
    Screen *screen = calloc(1, sizeof(*screen));
    if (!screen) return NULL;
    int number;
    screen->connection = connect_target(&number);
    if (xcb_connection_has_error(screen->connection)) goto fail;
    const xcb_setup_t *setup = xcb_get_setup(screen->connection);
    if (number != 0 || setup->image_byte_order != XCB_IMAGE_ORDER_LSB_FIRST) goto fail;
    const xcb_screen_t *root = xcb_setup_roots_iterator(setup).data;
    int supported = 0;
    for (xcb_format_iterator_t fmt = xcb_setup_pixmap_formats_iterator(setup);
         fmt.rem; xcb_format_next(&fmt)) {
        if (fmt.data->depth == root->root_depth && fmt.data->bits_per_pixel == 32)
            supported = 1;
    }
    if (!supported) goto fail;
    supported = 0;
    for (xcb_depth_iterator_t depth = xcb_screen_allowed_depths_iterator(root);
         depth.rem; xcb_depth_next(&depth)) {
        for (xcb_visualtype_iterator_t v = xcb_depth_visuals_iterator(depth.data);
             v.rem; xcb_visualtype_next(&v)) {
            if (v.data->visual_id == root->root_visual &&
                v.data->_class == XCB_VISUAL_CLASS_TRUE_COLOR &&
                v.data->red_mask == 0xff0000 && v.data->green_mask == 0xff00 &&
                v.data->blue_mask == 0xff) supported = 1;
        }
    }
    if (!supported) goto fail;
    screen->root = root->root;
    screen->control = xcb_get_extension_data(screen->connection, &xcb_test_id)->present;
    return screen;
fail:
    qd_screen_free(screen);
    return NULL;
}

int qd_screen_control(Screen *screen) { return screen->control; }

uint32_t qd_screen_size(Screen *screen) {
    xcb_get_geometry_reply_t *geometry = xcb_get_geometry_reply(screen->connection,
        xcb_get_geometry(screen->connection, screen->root), NULL);
    if (!geometry) return 0;
    uint32_t size = ((uint32_t)geometry->width << 16) | geometry->height;
    free(geometry);
    return size;
}

int qd_screen_input(Screen *screen, uint8_t type, uint8_t detail, int16_t x, int16_t y) {
    xcb_void_cookie_t cookie = xcb_test_fake_input_checked(screen->connection, type,
        detail, XCB_CURRENT_TIME, screen->root, x, y, 0);
    xcb_generic_error_t *error = xcb_request_check(screen->connection, cookie);
    int ok = !error && !xcb_connection_has_error(screen->connection);
    free(error);
    return ok;
}

typedef struct {
    Screen *screen;
    AVCodecContext *context;
    AVFrame *frame;
    AVPacket *packet;
    struct SwsContext *scale;
    uint32_t size;
    int64_t pts;
    xcb_get_image_reply_t *previous;
    int settle;
} Encoder;

// Encoder thread only. Scale its last source picture without reading a
// second display or asking the compositor for another capture session.
int qd_encoder_preview(Encoder *encoder, uint8_t *dst, int capacity) {
    if (!encoder || !dst || capacity<1 || encoder->pts<=0 || !encoder->frame) return 0;
    AVFrame *frame=encoder->frame;
    int w=frame->width,h=frame->height,edge=MAX(w,h);
    if (w<2 || h<2 || edge>16384 || frame->format!=AV_PIX_FMT_YUV420P) return 0;
    int width=MAX(1,w*MIN(480,edge)/edge),height=MAX(1,h*MIN(480,edge)/edge);
    GdkPixbuf *thumb=gdk_pixbuf_new(GDK_COLORSPACE_RGB,FALSE,8,width,height);
    if (!thumb) return 0;
    struct SwsContext *scale=sws_getContext(w,h,AV_PIX_FMT_YUV420P,width,height,AV_PIX_FMT_RGB24,SWS_BILINEAR,NULL,NULL,NULL);
    int result=0;
    if(scale) {
        uint8_t *image[4]={gdk_pixbuf_get_pixels(thumb)};
        int stride[4]={gdk_pixbuf_get_rowstride(thumb)};
        if (sws_scale(scale,(const uint8_t *const *)frame->data,frame->linesize,0,h,image,stride)==height) {
            gchar *encoded=NULL;
            gsize size=0;
            if (gdk_pixbuf_save_to_buffer(thumb,&encoded,&size,"jpeg",NULL,"quality","62",NULL)
                && encoded && size>0 && size<=(gsize)capacity) {
                memcpy(dst,encoded,size);
                result=(int)size;
            }
            g_free(encoded);
        }
        sws_freeContext(scale);
    }
    g_object_unref(thumb);
    return result;
}

void qd_encoder_free(Encoder *encoder) {
    if (!encoder) return;
    avcodec_free_context(&encoder->context);
    av_frame_free(&encoder->frame);
    av_packet_free(&encoder->packet);
    sws_freeContext(encoder->scale);
    free(encoder->previous);
    qd_screen_free(encoder->screen);
    free(encoder);
}

Encoder *qd_encoder_open(uint32_t size, int width, int height, int fps, int mbps, int portal) {
    const AVCodec *codec = avcodec_find_encoder_by_name("libx264");
    if (!codec) return NULL;
    Encoder *encoder = calloc(1, sizeof(*encoder));
    if (!encoder) return NULL;
    if (!portal) encoder->screen = qd_screen_open();
    encoder->context = avcodec_alloc_context3(codec);
    encoder->frame = av_frame_alloc();
    encoder->packet = av_packet_alloc();
    encoder->size = size;
    if ((!portal && !encoder->screen) || !encoder->context || !encoder->frame || !encoder->packet) goto fail;
    AVCodecContext *ctx = encoder->context;
    ctx->width = width;
    ctx->height = height;
    ctx->pix_fmt = AV_PIX_FMT_YUV420P;
    ctx->time_base = (AVRational){1, fps};
    ctx->framerate = (AVRational){fps, 1};
    ctx->bit_rate = (int64_t)mbps * 1000000;
    ctx->rc_max_rate = ctx->bit_rate;
    ctx->rc_buffer_size = ctx->bit_rate;
    ctx->thread_count = 2;
    ctx->gop_size = fps * 2;
    ctx->max_b_frames = 0;
    av_opt_set(ctx->priv_data, "preset", "ultrafast", 0);
    av_opt_set(ctx->priv_data, "tune", "zerolatency", 0);
    av_opt_set(ctx->priv_data, "profile", "baseline", 0);
    av_opt_set(ctx->priv_data, "x264-params", "annexb=1:repeat-headers=1", 0);
    if (avcodec_open2(ctx, codec, NULL) < 0) goto fail;
    encoder->frame->width = width;
    encoder->frame->height = height;
    encoder->frame->format = ctx->pix_fmt;
    if (av_frame_get_buffer(encoder->frame, 0) < 0) goto fail;
    encoder->scale = sws_getContext(size >> 16, size & 0xffff, AV_PIX_FMT_BGR0, width,
        height, ctx->pix_fmt, SWS_FAST_BILINEAR, NULL, NULL, NULL);
    if (encoder->scale) return encoder;
fail:
    qd_encoder_free(encoder);
    return NULL;
}

int qd_encoder_pixels(Encoder *encoder, int key, const uint8_t *pixels, int pitch,
                      const uint8_t **bytes) {
    const uint8_t *source[] = {pixels};
    int stride[] = {pitch};
    int height = encoder->size & 0xffff;
    if (av_frame_make_writable(encoder->frame) < 0 ||
        sws_scale(encoder->scale, source, stride, 0, height,
                  encoder->frame->data, encoder->frame->linesize) != encoder->frame->height) return -1;
    encoder->frame->pict_type = key ? AV_PICTURE_TYPE_I : AV_PICTURE_TYPE_NONE;
    encoder->frame->pts = encoder->pts++;
    av_packet_unref(encoder->packet);
    if (avcodec_send_frame(encoder->context, encoder->frame) < 0 ||
        avcodec_receive_packet(encoder->context, encoder->packet) < 0) return -1;
    *bytes = encoder->packet->data;
    return encoder->packet->size;
}

#define SETTLE_FRAMES 3

// A resize discards the frame and leaves the recovery transaction to the shared host.
int qd_encoder_frame(Encoder *encoder, int key, const uint8_t **bytes) {
    Screen *screen = encoder->screen;
    uint16_t width = encoder->size >> 16, height = encoder->size & 0xffff;
    uint32_t current = qd_screen_size(screen);
    if (!current) return -1;
    if (current != encoder->size) return 0;
    xcb_get_image_reply_t *image = xcb_get_image_reply(screen->connection,
        xcb_get_image(screen->connection, XCB_IMAGE_FORMAT_Z_PIXMAP, screen->root,
                      0, 0, width, height, UINT32_MAX), NULL);
    if (qd_screen_size(screen) != encoder->size) {
        free(image);
        return 0;
    }
    if (!image || xcb_get_image_data_length(image) != 4 * width * height) {
        free(image);
        return -1;
    }
    // An unchanged screen is not converted or encoded again. A few frames after the last change
    // are still sent so the encoder can finish refining the picture the viewer keeps looking at.
    size_t length = (size_t)4 * width * height;
    if (encoder->previous &&
        !memcmp(xcb_get_image_data(encoder->previous), xcb_get_image_data(image), length)) {
        if (!key && !encoder->settle) {
            free(image);
            return 0;
        }
        if (encoder->settle) encoder->settle--;
    } else {
        encoder->settle = SETTLE_FRAMES;
    }
    free(encoder->previous);
    encoder->previous = image;
    return qd_encoder_pixels(encoder, key, xcb_get_image_data(image), width * 4, bytes);
}

/* Called off the GUI thread. Closing the duplicated descriptor releases
 * only our idle inhibitor. It never blocks explicit sleep or shutdown. */
int qd_idle_inhibitor(void) {
    sd_bus *bus = NULL;
    sd_bus_message *reply = NULL;
    int owned = -1, fd = -1;
    if (sd_bus_open_system(&bus) >= 0 &&
        sd_bus_set_method_call_timeout(bus, 3000000) >= 0 &&
        sd_bus_call_method(bus, "org.freedesktop.login1", "/org/freedesktop/login1",
                           "org.freedesktop.login1.Manager", "Inhibit", NULL, &reply, "ssss",
                           "idle", "QuietDesk", "Screen sharing", "block") >= 0 &&
        sd_bus_message_read(reply, "h", &fd) > 0 && fd >= 0) {
        owned = fcntl(fd, F_DUPFD_CLOEXEC, 3);
    }
    sd_bus_message_unref(reply);
    sd_bus_unref(bus);
    return owned;
}
