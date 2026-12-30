#include <gio/gio.h>
#include <gio/gunixfdlist.h>
#include <gst/app/gstappsink.h>
#include <gst/video/video.h>
#include <linux/input-event-codes.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>

#define DESKTOP "org.freedesktop.portal.Desktop"
#define PORTAL_PATH "/org/freedesktop/portal/desktop"
#define SCREEN "org.freedesktop.portal.ScreenCast"
#define REMOTE "org.freedesktop.portal.RemoteDesktop"
#define SESSION "org.freedesktop.portal.Session"
#define DBUS "org.freedesktop.DBus"
#define DBUS_PATH "/org/freedesktop/DBus"

typedef enum { CREATE, DEVICES, SOURCES, START, STREAM } Step;

typedef struct {
    GDBusConnection *bus;
    char *owner, *session, *request;
    guint response_signal, closed_signal, owner_signal;
    GVariant *response;
    Step step;
    unsigned devices, node;
    int logical_width, logical_height, fd;
    const char *failure;
    gboolean control, cancelled;
    GstElement *pipeline;
    GstAppSink *sink;
} Portal;

static GVariant *options(void) {
    return g_variant_new_array(G_VARIANT_TYPE("{sv}"), NULL, 0);
}

static GVariant *call(Portal *p, const char *destination, const char *path, const char *iface,
                      const char *method, GVariant *args, const GVariantType *reply) {
    return g_dbus_connection_call_sync(p->bus, destination, path, iface, method, args,
        reply, G_DBUS_CALL_FLAGS_NONE, 750, NULL, NULL);
}

static unsigned property(Portal *p, const char *iface, const char *name) {
    // The first query can activate a cold desktop portal and its backend.
    g_autoptr(GVariant) result = g_dbus_connection_call_sync(p->bus, p->owner ? p->owner : DESKTOP,
        PORTAL_PATH, DBUS ".Properties", "Get", g_variant_new("(ss)", iface, name),
        G_VARIANT_TYPE("(v)"), G_DBUS_CALL_FLAGS_NONE, p->owner ? 750 : 5000, NULL, NULL);
    if (!result) return 0;
    g_autoptr(GVariant) value = NULL;
    g_variant_get(result, "(v)", &value);
    return g_variant_is_of_type(value, G_VARIANT_TYPE_UINT32) ? g_variant_get_uint32(value) : 0;
}

void qd_portal_cancel(Portal *p) {
    if (p->cancelled) return;
    p->cancelled = TRUE;
    if (p->pipeline) gst_element_set_state(p->pipeline, GST_STATE_NULL);
    if (!p->bus || g_dbus_connection_is_closed(p->bus)) return;
    if (p->request) {
        g_autoptr(GVariant) closed = g_dbus_connection_call_sync(p->bus, p->owner, p->request,
            "org.freedesktop.portal.Request", "Close", NULL, G_VARIANT_TYPE_UNIT,
            G_DBUS_CALL_FLAGS_NO_AUTO_START, 250, NULL, NULL);
    }
    if (p->session) {
        g_autoptr(GVariant) closed = g_dbus_connection_call_sync(p->bus, p->owner, p->session,
            SESSION, "Close", NULL, G_VARIANT_TYPE_UNIT, G_DBUS_CALL_FLAGS_NO_AUTO_START, 250, NULL, NULL);
    }
    // Disconnect also drops requests and sessions whose responses are still in flight.
    g_dbus_connection_close_sync(p->bus, NULL, NULL);
}

void qd_portal_free(Portal *p) {
    qd_portal_cancel(p);
    if (p->bus) {
        if (p->response_signal) g_dbus_connection_signal_unsubscribe(p->bus, p->response_signal);
        if (p->closed_signal) g_dbus_connection_signal_unsubscribe(p->bus, p->closed_signal);
        if (p->owner_signal) g_dbus_connection_signal_unsubscribe(p->bus, p->owner_signal);
        g_object_unref(p->bus);
    }
    if (p->pipeline) gst_object_unref(p->pipeline);
    if (p->fd >= 0) close(p->fd);
    g_clear_pointer(&p->response, g_variant_unref);
    g_free(p->session);
    g_free(p->request);
    g_free(p->owner);
    g_free(p);
}

static void receive_signal(GDBusConnection *bus, const char *sender, const char *path,
                           const char *iface, const char *name, GVariant *args, gpointer data) {
    (void)bus;
    (void)sender;
    (void)iface;
    Portal *p = data;
    if (p->cancelled || p->failure) return;
    if (!strcmp(name, "NameOwnerChanged")) {
        const char *old_owner, *new_owner;
        g_variant_get(args, "(&s&s&s)", NULL, &old_owner, &new_owner);
        if (!strcmp(old_owner, p->owner) && strcmp(new_owner, p->owner))
            p->failure = "The desktop portal service restarted";
    } else if (!strcmp(name, "Closed") && !g_strcmp0(path, p->session)) {
        p->failure = "The desktop revoked screen sharing";
    } else if (!strcmp(name, "Response") && !g_strcmp0(path, p->request)
               && !p->response && g_variant_is_of_type(args, G_VARIANT_TYPE("(ua{sv})"))) {
        p->response = g_variant_ref(args);
    }
}

static gboolean request(Portal *p, Step step) {
    char token[40];
    g_autofree char *guid = g_dbus_generate_guid();
    g_snprintf(token, sizeof(token), "qd_%s", guid);
    g_autofree char *sender = g_strdup(g_dbus_connection_get_unique_name(p->bus) + 1);
    g_strdelimit(sender, ".", '_');
    GVariantBuilder builder;
    g_variant_builder_init(&builder, G_VARIANT_TYPE_VARDICT);
    g_variant_builder_add(&builder, "{sv}", "handle_token", g_variant_new_string(token));
    const char *iface = p->control ? REMOTE : SCREEN;
    const char *method;
    const char *format = "(o@a{sv})";
    GVariant *args;
    if (step == CREATE) {
        g_variant_builder_add(&builder, "{sv}", "session_handle_token", g_variant_new_string(token));
        p->session = g_strdup_printf("/org/freedesktop/portal/desktop/session/%s/%s", sender, token);
        method = "CreateSession";
        args = g_variant_new("(@a{sv})", g_variant_builder_end(&builder));
    } else {
        switch (step) {
        case DEVICES:
            method = "SelectDevices";
            g_variant_builder_add(&builder, "{sv}", "types", g_variant_new_uint32(3));
            break;
        case SOURCES: {
            iface = SCREEN;
            method = "SelectSources";
            unsigned sources = property(p, SCREEN, "AvailableSourceTypes") & (p->control ? 1 : 3);
            if (!sources) {
                g_variant_builder_clear(&builder);
                return FALSE;
            }
            g_variant_builder_add(&builder, "{sv}", "types", g_variant_new_uint32(sources));
            if (property(p, SCREEN, "AvailableCursorModes") & 2)
                g_variant_builder_add(&builder, "{sv}", "cursor_mode", g_variant_new_uint32(2));
            break;
        }
        case START:
            method = "Start";
            format = "(os@a{sv})";
            break;
        default:
            g_variant_builder_clear(&builder);
            return FALSE;
        }
        args = step == START
            ? g_variant_new(format, p->session, "", g_variant_builder_end(&builder))
            : g_variant_new(format, p->session, g_variant_builder_end(&builder));
    }

    g_free(p->request);
    p->request = g_strdup_printf("/org/freedesktop/portal/desktop/request/%s/%s", sender, token);
    p->step = step;
    g_autoptr(GVariant) result = call(p, p->owner, PORTAL_PATH, iface, method, args, G_VARIANT_TYPE("(o)"));
    const char *path;
    if (!result) return FALSE;
    g_variant_get(result, "(&o)", &path);
    return !strcmp(path, p->request);
}

static gboolean unattended_kde_portal(Portal *p) {
    // Plasma 5.27 can grant RemoteDesktop to an unsandboxed app without
    // displaying the consent dialog. The frontend does not expose the backend
    // build or provide a way to require that dialog.
    const char *desktop = g_getenv("XDG_CURRENT_DESKTOP");
    g_auto(GStrv) desktops = g_strsplit(desktop ? desktop : "", ":", -1);
    for (char **name = desktops; *name; ++name)
        if (!g_ascii_strcasecmp(*name, "KDE")) return TRUE;

    g_autoptr(GVariant) result = call(p, DBUS, DBUS_PATH, DBUS, "NameHasOwner",
        g_variant_new("(s)", "org.freedesktop.impl.portal.desktop.kde"), G_VARIANT_TYPE("(b)"));
    gboolean owned = TRUE;
    if (result) g_variant_get(result, "(b)", &owned);
    return owned;
}

Portal *qd_portal_open(void) {
    Portal *p = g_new0(Portal, 1);
    p->fd = -1;
    p->failure = "ScreenCast is unavailable on this desktop";
    g_autofree char *address = g_dbus_address_get_for_bus_sync(G_BUS_TYPE_SESSION, NULL, NULL);
    if (!address) return p;
    p->bus = g_dbus_connection_new_for_address_sync(address,
        G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT | G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION,
        NULL, NULL, NULL);
    if (!p->bus) return p;
    unsigned sources = property(p, SCREEN, "AvailableSourceTypes");
    g_autoptr(GVariant) owner = call(p, DBUS, DBUS_PATH, DBUS, "GetNameOwner",
        g_variant_new("(s)", DESKTOP), G_VARIANT_TYPE("(s)"));
    if (!owner || !(sources & 3)) return p;
    g_variant_get(owner, "(s)", &p->owner);
    if ((sources & 1) && !unattended_kde_portal(p))
        p->devices = property(p, REMOTE, "AvailableDeviceTypes");
    p->response_signal = g_dbus_connection_signal_subscribe(p->bus, p->owner,
        "org.freedesktop.portal.Request", "Response", NULL, NULL, 0, receive_signal, p, NULL);
    p->closed_signal = g_dbus_connection_signal_subscribe(p->bus, p->owner, SESSION, "Closed",
        NULL, NULL, 0, receive_signal, p, NULL);
    p->owner_signal = g_dbus_connection_signal_subscribe(p->bus, DBUS, DBUS, "NameOwnerChanged",
        DBUS_PATH, DESKTOP, 0, receive_signal, p, NULL);
    p->failure = NULL;
    return p;
}

int qd_portal_control(Portal *p) {
    return (p->devices & 3) == 3;
}

void qd_portal_start(Portal *p, int control) {
    if (control && unattended_kde_portal(p)) {
        p->failure = "This desktop does not require system consent for remote control";
        return;
    }
    p->control = control != 0;
    if (!request(p, CREATE)) p->failure = "The desktop did not open a sharing request";
}

static gboolean open_stream(Portal *p, GVariant *results) {
    g_autoptr(GVariant) streams = g_variant_lookup_value(results, "streams", G_VARIANT_TYPE("a(ua{sv})"));
    if (!streams || g_variant_n_children(streams) != 1) return FALSE;
    g_autoptr(GVariant) props = NULL;
    g_variant_get_child(streams, 0, "(u@a{sv})", &p->node, &props);
    if (!p->node || p->node == G_MAXUINT32) return FALSE;
    uint64_t serial = 0;
    if (p->control) {
        p->devices = 0;
        g_variant_lookup(results, "devices", "u", &p->devices);
        g_variant_lookup(props, "size", "(ii)", &p->logical_width, &p->logical_height);
        p->control = (p->devices & 3) == 3 && p->logical_width > 0 && p->logical_height > 0;
    }
    g_variant_lookup(props, "pipewire-serial", "t", &serial);
    g_autoptr(GUnixFDList) descriptors = NULL;
    g_autoptr(GVariant) result = g_dbus_connection_call_with_unix_fd_list_sync(p->bus,
        p->owner, PORTAL_PATH, SCREEN, "OpenPipeWireRemote",
        g_variant_new("(o@a{sv})", p->session, options()), G_VARIANT_TYPE("(h)"),
        G_DBUS_CALL_FLAGS_NO_AUTO_START, 750, NULL, &descriptors, NULL, NULL);
    int handle;
    if (!result || !descriptors) return FALSE;
    g_variant_get(result, "(h)", &handle);
    if (handle < 0 || handle >= g_unix_fd_list_get_length(descriptors)) return FALSE;
    p->fd = g_unix_fd_list_get(descriptors, handle, NULL);
    if (p->fd < 0 || !gst_init_check(NULL, NULL, NULL)) return FALSE;
    g_autoptr(GError) error = NULL;
    p->pipeline = gst_parse_launch(
        "pipewiresrc name=source ! videoconvert ! video/x-raw,format=BGRx ! "
        "appsink name=capture max-buffers=1 drop=true sync=false enable-last-sample=false", &error);
    if (!p->pipeline || error) return FALSE;
    g_autoptr(GstElement) source = gst_bin_get_by_name(GST_BIN(p->pipeline), "source");
    // The pipeline owns the elements throughout its lifetime. pipewiresrc duplicates fd.
    g_autoptr(GstElement) sink = gst_bin_get_by_name(GST_BIN(p->pipeline), "capture");
    p->sink = GST_APP_SINK(sink);
    char target[24];
    g_object_set(source, "fd", p->fd, NULL);
    if (serial) {
        g_snprintf(target, sizeof(target), "%" G_GUINT64_FORMAT, serial);
        g_object_set(source, "target-object", target, NULL);
    } else {
        g_snprintf(target, sizeof(target), "%u", p->node);
        g_object_set(source, "path", target, NULL);
    }
    p->step = STREAM;
    return gst_element_set_state(p->pipeline, GST_STATE_PLAYING) != GST_STATE_CHANGE_FAILURE;
}

static void advance(Portal *p) {
    g_autoptr(GVariant) response = g_steal_pointer(&p->response);
    g_autoptr(GVariant) results = NULL;
    g_clear_pointer(&p->request, g_free);
    unsigned code;
    g_variant_get(response, "(u@a{sv})", &code, &results);
    if (code != 0) {
        p->failure = code == 1 ? "Screen selection was cancelled" : "The desktop refused screen sharing";
        return;
    }
    gboolean ok = FALSE;
    switch (p->step) {
    case CREATE: {
        // Released portals use a string for this object path.
        const char *session = NULL;
        if (!g_variant_lookup(results, "session_handle", "&s", &session))
            g_variant_lookup(results, "session_handle", "&o", &session);
        ok = !g_strcmp0(session, p->session) && request(p, p->control ? DEVICES : SOURCES);
        break;
    }
    case DEVICES: ok = request(p, SOURCES); break;
    case SOURCES: ok = request(p, START); break;
    case START: ok = open_stream(p, results); break;
    case STREAM: break;
    }
    if (!ok) p->failure = "The desktop portal or its PipeWire screen source is unavailable";
}

uint32_t qd_portal_size(Portal *p) {
    if (!p->sink) return 0;
    g_autoptr(GstPad) pad = gst_element_get_static_pad(GST_ELEMENT(p->sink), "sink");
    g_autoptr(GstCaps) caps = gst_pad_get_current_caps(pad);
    GstVideoInfo info;
    if (!caps || !gst_video_info_from_caps(&info, caps) || info.width > 8192 || info.height > 8192)
        return 0;
    return ((uint32_t)info.width << 16) | info.height;
}

const char *qd_portal_poll(Portal *p) {
    if (p->failure) return p->failure;
    if (p->cancelled || g_dbus_connection_is_closed(p->bus)) return "The desktop portal disconnected";
    if (p->response) advance(p);
    if (p->step == STREAM && !p->failure) {
        g_autoptr(GstBus) bus = gst_element_get_bus(p->pipeline);
        g_autoptr(GstMessage) event = gst_bus_pop_filtered(bus, GST_MESSAGE_ERROR | GST_MESSAGE_EOS);
        if (event) p->failure = "The PipeWire screen source ended";
    }
    return p->failure;
}

int qd_portal_input_enabled(Portal *p) { return p->control; }

int qd_portal_input(Portal *p, uint8_t kind, uint8_t detail, double x, double y) {
    if (!p->control || p->cancelled || p->failure) return FALSE;
    const char *method;
    GVariant *args;
    switch (kind) {
    case 2: case 3:
        method = "NotifyKeyboardKeycode";
        args = g_variant_new("(o@a{sv}iu)", p->session, options(), (int)detail - 8, kind == 2);
        break;
    case 4: case 5: {
        if (detail >= 4 && detail <= 7) {
            if (kind == 5) return TRUE;
            method = "NotifyPointerAxisDiscrete";
            args = g_variant_new("(o@a{sv}ui)", p->session, options(), detail >= 6,
                detail == 4 || detail == 6 ? -1 : 1);
        } else {
            const int buttons[] = {0, BTN_LEFT, BTN_MIDDLE, BTN_RIGHT, 0, 0, 0, 0, BTN_SIDE, BTN_EXTRA};
            if (detail >= G_N_ELEMENTS(buttons) || !buttons[detail]) return FALSE;
            method = "NotifyPointerButton";
            args = g_variant_new("(o@a{sv}iu)", p->session, options(), buttons[detail], kind == 4);
        }
        break;
    }
    case 6:
        method = "NotifyPointerMotionAbsolute";
        args = g_variant_new("(o@a{sv}udd)", p->session, options(), p->node,
            x * (p->logical_width - 1), y * (p->logical_height - 1));
        break;
    default: return FALSE;
    }
    g_autoptr(GVariant) result = call(p, p->owner, PORTAL_PATH, REMOTE, method, args, G_VARIANT_TYPE_UNIT);
    if (!result) p->failure = "The desktop portal stopped accepting remote input";
    return result != NULL;
}

extern int qd_encoder_pixels(void *, int, const uint8_t *, int, const uint8_t **);

int qd_portal_frame(Portal *p, void *encoder, uint32_t size, int key, const uint8_t **bytes) {
    g_autoptr(GstSample) sample = gst_app_sink_try_pull_sample(p->sink, 0);
    if (!sample) return 0;
    GstVideoInfo info;
    GstVideoFrame frame;
    if (!gst_video_info_from_caps(&info, gst_sample_get_caps(sample)) ||
        info.width != (int)(size >> 16) || info.height != (int)(size & 0xffff) ||
        !gst_video_frame_map(&frame, &info, gst_sample_get_buffer(sample), GST_MAP_READ)) return -1;
    int stride = GST_VIDEO_FRAME_PLANE_STRIDE(&frame, 0);
    int result = -1;
    const uint8_t *pixels = GST_VIDEO_FRAME_PLANE_DATA(&frame, 0);
    size_t offset = (uintptr_t)pixels - (uintptr_t)frame.map[0].data;
    if (stride >= info.width * 4 && offset <= frame.map[0].size &&
        (size_t)stride * (info.height - 1) + info.width * 4 <= frame.map[0].size - offset)
        result = qd_encoder_pixels(encoder, key, pixels, stride, bytes);
    gst_video_frame_unmap(&frame);
    return result;
}
