#include "my_application.h"

#include <flutter_linux/flutter_linux.h>

#include "flutter/generated_plugin_registrant.h"
#include "stream_texture_plugin.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  GtkWindow* main_window;
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
  GtkStatusIcon* tray_icon;
#pragma GCC diagnostic pop
  GtkWidget* tray_menu;
  gboolean quit_requested;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

static void show_main_window(MyApplication* self) {
  if (self->main_window == nullptr) {
    return;
  }
  gtk_widget_show(GTK_WIDGET(self->main_window));
  gtk_window_deiconify(self->main_window);
  gtk_window_present(self->main_window);
}

#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"

static void tray_activate_cb(GtkStatusIcon* /*status_icon*/,
                             gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (self->main_window == nullptr) {
    return;
  }
  if (gtk_widget_get_visible(GTK_WIDGET(self->main_window))) {
    gtk_widget_hide(GTK_WIDGET(self->main_window));
  } else {
    show_main_window(self);
  }
}

static void tray_menu_show_cb(GtkMenuItem* /*item*/, gpointer user_data) {
  show_main_window(MY_APPLICATION(user_data));
}

static void tray_menu_quit_cb(GtkMenuItem* /*item*/, gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  self->quit_requested = TRUE;
  if (self->tray_icon != nullptr) {
    gtk_status_icon_set_visible(self->tray_icon, FALSE);
  }
  if (self->main_window != nullptr) {
    gtk_widget_destroy(GTK_WIDGET(self->main_window));
    self->main_window = nullptr;
  }
  g_application_quit(G_APPLICATION(self));
}

static void tray_popup_menu_cb(GtkStatusIcon* status_icon,
                               guint button,
                               guint activate_time,
                               gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (self->tray_menu == nullptr) {
    return;
  }
  gtk_widget_show_all(self->tray_menu);
  gtk_menu_popup(GTK_MENU(self->tray_menu), nullptr, nullptr,
                 gtk_status_icon_position_menu, status_icon, button,
                 activate_time);
}

static gboolean window_delete_event_cb(GtkWidget* widget,
                                       GdkEvent* /*event*/,
                                       gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (!self->quit_requested && self->tray_icon != nullptr &&
      gtk_status_icon_is_embedded(self->tray_icon)) {
    gtk_widget_hide(widget);
    return TRUE;
  }
  return FALSE;
}

static void window_destroy_cb(GtkWidget* /*widget*/, gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  self->main_window = nullptr;
}

static void setup_system_tray(MyApplication* self) {
  if (self->tray_icon != nullptr) {
    return;
  }

  g_autofree gchar* exe_path = g_file_read_link("/proc/self/exe", nullptr);
  g_autofree gchar* bundled_icon = nullptr;
  if (exe_path != nullptr) {
    g_autofree gchar* exe_dir = g_path_get_dirname(exe_path);
    gchar* candidate =
        g_build_filename(exe_dir, "data", "flutter_assets", "assets",
                         "icon.png", nullptr);
    if (g_file_test(candidate, G_FILE_TEST_IS_REGULAR)) {
      bundled_icon = candidate;
    } else {
      g_free(candidate);
    }
  }

  if (bundled_icon != nullptr) {
    self->tray_icon = gtk_status_icon_new_from_file(bundled_icon);
  } else {
    self->tray_icon = gtk_status_icon_new_from_icon_name("network-workgroup");
  }

  gtk_status_icon_set_title(self->tray_icon, "NodeDeck");
  gtk_status_icon_set_tooltip_text(self->tray_icon, "NodeDeck");
  gtk_status_icon_set_visible(self->tray_icon, TRUE);

  self->tray_menu = gtk_menu_new();
  g_object_ref_sink(self->tray_menu);
  GtkWidget* show_item = gtk_menu_item_new_with_label("Show NodeDeck");
  GtkWidget* separator = gtk_separator_menu_item_new();
  GtkWidget* quit_item = gtk_menu_item_new_with_label("Quit NodeDeck");

  g_signal_connect(show_item, "activate", G_CALLBACK(tray_menu_show_cb), self);
  g_signal_connect(quit_item, "activate", G_CALLBACK(tray_menu_quit_cb), self);

  gtk_menu_shell_append(GTK_MENU_SHELL(self->tray_menu), show_item);
  gtk_menu_shell_append(GTK_MENU_SHELL(self->tray_menu), separator);
  gtk_menu_shell_append(GTK_MENU_SHELL(self->tray_menu), quit_item);

  g_signal_connect(self->tray_icon, "activate", G_CALLBACK(tray_activate_cb),
                   self);
  g_signal_connect(self->tray_icon, "popup-menu",
                   G_CALLBACK(tray_popup_menu_cb), self);
}

#pragma GCC diagnostic pop

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);

  if (self->main_window != nullptr) {
    show_main_window(self);
    return;
  }

  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  self->main_window = window;
  gtk_window_set_default_size(window, 1240, 820);
  gtk_widget_set_size_request(GTK_WIDGET(window), 860, 580);

  // If you want to use a header bar, uncomment the following lines.
  // Header bars are commonly used in GNOME based desktop environments and
  // allow additional widgets to be added to the title bar.
  // See https://docs.gtk.org/gtk3/class.HeaderBar.html
  // GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
  // gtk_widget_show(GTK_WIDGET(header_bar));
  // gtk_header_bar_set_show_close_button(header_bar, TRUE);
  // gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));

  gtk_window_set_title(window, "NodeDeck");
  {
    g_autofree gchar* exe_path = g_file_read_link("/proc/self/exe", nullptr);
    if (exe_path != nullptr) {
      g_autofree gchar* exe_dir = g_path_get_dirname(exe_path);
      g_autofree gchar* icon_path = g_build_filename(
          exe_dir, "data", "flutter_assets", "assets", "icon.png", nullptr);
      if (g_file_test(icon_path, G_FILE_TEST_IS_REGULAR)) {
        gtk_window_set_icon_from_file(window, icon_path, nullptr);
      }
    }
  }

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  setup_system_tray(self);
  g_signal_connect(window, "delete-event", G_CALLBACK(window_delete_event_cb),
                   self);
  g_signal_connect(window, "destroy", G_CALLBACK(window_destroy_cb), self);

  // Show the top-level window so GTK realizes the FlView and starts the Flutter
  // engine immediately on both desktop X11/Wayland and virtual Xorg displays.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_show(GTK_WIDGET(window));
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));
  g_autoptr(FlPluginRegistrar) stream_texture_registrar =
      fl_plugin_registry_get_registrar_for_plugin(FL_PLUGIN_REGISTRY(view),
                                                  "StreamTexturePlugin");
  if (stream_texture_registrar != nullptr) {
    stream_texture_plugin_register_with_registrar(stream_texture_registrar);
  }

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
  if (self->tray_icon != nullptr) {
    gtk_status_icon_set_visible(self->tray_icon, FALSE);
    g_clear_object(&self->tray_icon);
  }
#pragma GCC diagnostic pop
  if (self->tray_menu != nullptr) {
    gtk_widget_destroy(self->tray_menu);
    g_clear_object(&self->tray_menu);
  }
  self->main_window = nullptr;
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_NON_UNIQUE, nullptr));
}
