// StatusNotifier and platform services only. All workspace pages live in Tauri.
#include <libayatana-appindicator/app-indicator.h>
#include <gtk/gtk.h>
#include <signal.h>
#include <stdint.h>

typedef struct {
    AppIndicator *indicator;
    GtkWidget *menu;
    int connected;
    guint watcher;
    uint64_t pending;
    GtkWidget *dialog;
} DeskTray;

static volatile sig_atomic_t interrupted;
static void shutdown_signal(int signo) {
    (void)signo;
    interrupted = 1;
}

static void watcher_up(GDBusConnection *connection, const gchar *name, const gchar *owner, gpointer context) {
    (void)connection; (void)name; (void)owner;
    ((DeskTray *)context)->connected = 1;
}
static void watcher_down(GDBusConnection *connection, const gchar *name, gpointer context) {
    (void)connection; (void)name;
    ((DeskTray *)context)->connected = 0;
}

DeskTray *qd_tray_open(void) {
    if (!gtk_init_check(NULL, NULL)) return NULL;
    signal(SIGTERM, shutdown_signal);
    signal(SIGINT, shutdown_signal);
    DeskTray *tray = g_new0(DeskTray, 1);
    const char *icon = gtk_icon_theme_has_icon(gtk_icon_theme_get_default(), "quietdesk") ? "quietdesk" : "computer";
    tray->indicator = g_object_new(app_indicator_get_type(), "id", "quietdesk", "category", "ApplicationStatus", "icon-name", icon, NULL);
    app_indicator_set_attention_icon_full(tray->indicator, icon, "QuietDesk");
    app_indicator_set_title(tray->indicator, "QuietDesk");
    tray->watcher = g_bus_watch_name(G_BUS_TYPE_SESSION, "org.kde.StatusNotifierWatcher",
        G_BUS_NAME_WATCHER_FLAGS_NONE, watcher_up, watcher_down, tray, NULL);
    return tray;
}

int qd_tray_connected(DeskTray *tray) { return tray->connected; }

uint64_t qd_tray_poll(DeskTray *tray) {
    for (int i = 0; i < 32 && g_main_context_iteration(NULL, FALSE); ++i) {}
    uint64_t action = tray->pending;
    tray->pending = 0;
    return interrupted ? UINT64_MAX : action;
}

static void choose(GtkMenuItem *item, gpointer context) {
    DeskTray *tray = context;
    const uint64_t *id = g_object_get_data(G_OBJECT(item), "quietdesk-id");
    if (!tray->dialog && !tray->pending && id) tray->pending = *id;
}

GtkWidget *qd_tray_begin(void) {
    GtkWidget *menu = gtk_menu_new();
    return g_object_ref_sink(menu);
}

GtkWidget *qd_tray_add(DeskTray *tray, GtkWidget *menu, const char *title, uint64_t id) {
    GtkWidget *item = title ? gtk_menu_item_new_with_label(title) : gtk_separator_menu_item_new();
    gtk_menu_shell_append(GTK_MENU_SHELL(menu), item);
    if (!title) return NULL;
    if (id == 0) {
        GtkWidget *sub = gtk_menu_new();
        gtk_menu_item_set_submenu(GTK_MENU_ITEM(item), sub);
        return sub;
    }
    uint64_t *key = g_new(uint64_t, 1);
    *key = id;
    g_object_set_data_full(G_OBJECT(item), "quietdesk-id", key, g_free);
    g_signal_connect(item, "activate", G_CALLBACK(choose), tray);
    return NULL;
}

void qd_tray_apply(DeskTray *tray, GtkWidget *menu, int sharing) {
    gtk_widget_show_all(menu);
    app_indicator_set_menu(tray->indicator, GTK_MENU(menu));
    app_indicator_set_status(tray->indicator, sharing ? APP_INDICATOR_STATUS_ATTENTION : APP_INDICATOR_STATUS_ACTIVE);
    if (tray->menu) {
        gtk_widget_destroy(tray->menu);
        g_object_unref(tray->menu);
    }
    tray->menu = menu;
}

static void confirmed(GtkDialog *dialog, gint response, gpointer context) {
    DeskTray *tray = context;
    tray->dialog = NULL;
    tray->pending = response == GTK_RESPONSE_ACCEPT ? UINT64_MAX - 1 : UINT64_MAX - 2;
    gtk_widget_destroy(GTK_WIDGET(dialog));
}

void qd_tray_confirm(DeskTray *tray, const char *title, const char *cancel, const char *accept) {
    if (tray->dialog) return;
    GtkWidget *dialog = gtk_message_dialog_new(NULL, GTK_DIALOG_MODAL, GTK_MESSAGE_QUESTION, GTK_BUTTONS_NONE, "%s", title);
    gtk_window_set_title(GTK_WINDOW(dialog), "QuietDesk");
    gtk_dialog_add_buttons(GTK_DIALOG(dialog), cancel, GTK_RESPONSE_CANCEL, accept, GTK_RESPONSE_ACCEPT, NULL);
    gtk_dialog_set_default_response(GTK_DIALOG(dialog), GTK_RESPONSE_CANCEL);
    tray->dialog = dialog;
    g_signal_connect(dialog, "response", G_CALLBACK(confirmed), tray);
    gtk_widget_show_all(dialog);
    gtk_window_present(GTK_WINDOW(dialog));
}

void qd_tray_free(DeskTray *tray) {
    if (tray->dialog) gtk_widget_destroy(tray->dialog);
    g_bus_unwatch_name(tray->watcher);
    app_indicator_set_status(tray->indicator, APP_INDICATOR_STATUS_PASSIVE);
    g_object_unref(tray->indicator);
    if (tray->menu) {
        gtk_widget_destroy(tray->menu);
        g_object_unref(tray->menu);
    }
    g_free(tray);
}

int qd_open_resource(const char *address, int folder) {
    gchar *owned = folder ? g_filename_to_uri(address, NULL, NULL) : NULL;
    const char *uri = folder ? owned : address;
    int opened = uri && g_app_info_launch_default_for_uri(uri, NULL, NULL);
    g_free(owned);
    return opened;
}

char *qd_gtk_clipboard_read(void) {
    return gtk_clipboard_wait_for_text(gtk_clipboard_get(GDK_SELECTION_CLIPBOARD));
}

void qd_copy_text(const char *text) {
    gtk_clipboard_set_text(gtk_clipboard_get(GDK_SELECTION_CLIPBOARD), text, -1);
}

void qd_gtk_clipboard_free(char *text) { g_free(text); }
