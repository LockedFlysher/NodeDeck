#include "my_application.h"

#include <dlfcn.h>
#include <cstring>
#include <fstream>
#include <sstream>
#include <string>
#include <flutter_linux/flutter_linux.h>

#include "flutter/generated_plugin_registrant.h"
#include "stream_texture_plugin.h"

static constexpr const char* kDeepLinkChannelName = "com.nodedeck.app/deeplink";

// Runtime AppIndicator3 loader (Wayland / modern GNOME native tray without hard build dep)
struct AppIndicatorApi {
  void* lib = nullptr;
  void* (*indicator_new)(const char* id, const char* icon_name, int category) = nullptr;
  void (*set_status)(void* ind, int status) = nullptr;
  void (*set_menu)(void* ind, GtkMenu* menu) = nullptr;
  void (*set_title)(void* ind, const char* title) = nullptr;
  void (*set_icon_full)(void* ind, const char* icon_name, const char* desc) = nullptr;
};

static bool load_app_indicator_api(AppIndicatorApi* api) {
  const char* libs[] = {
      "libayatana-appindicator3.so.1",
      "libappindicator3.so.1",
  };
  for (const char* name : libs) {
    void* h = dlopen(name, RTLD_LAZY | RTLD_LOCAL);
    if (!h) continue;
    api->lib = h;
    api->indicator_new = reinterpret_cast<decltype(api->indicator_new)>(
        dlsym(h, "app_indicator_new"));
    api->set_status = reinterpret_cast<decltype(api->set_status)>(
        dlsym(h, "app_indicator_set_status"));
    api->set_menu = reinterpret_cast<decltype(api->set_menu)>(
        dlsym(h, "app_indicator_set_menu"));
    api->set_title = reinterpret_cast<decltype(api->set_title)>(
        dlsym(h, "app_indicator_set_title"));
    api->set_icon_full = reinterpret_cast<decltype(api->set_icon_full)>(
        dlsym(h, "app_indicator_set_icon_full"));
    if (api->indicator_new && api->set_status && api->set_menu) {
      return true;
    }
    dlclose(h);
    *api = AppIndicatorApi{};
  }
  return false;
}

static void read_linux_settings_hints(bool* out_silent, bool* out_lang_zh) {
  *out_silent = false;
  *out_lang_zh = true;
  const gchar* home = g_get_home_dir();
  if (!home) return;
  g_autofree gchar* path =
      g_build_filename(home, ".config", "nodedeck", "settings.json", nullptr);
  std::ifstream ifs(path);
  if (!ifs.is_open()) return;
  std::ostringstream oss;
  oss << ifs.rdbuf();
  const std::string content = oss.str();
  if (content.find("\"language\":\"en\"") != std::string::npos ||
      content.find("\"language\": \"en\"") != std::string::npos) {
    *out_lang_zh = false;
  }
  if (content.find("\"silent_start\":true") != std::string::npos ||
      content.find("\"silent_start\": true") != std::string::npos) {
    *out_silent = true;
  }
}

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  GtkWindow* main_window;
  FlMethodChannel* deeplink_channel;
  gchar* pending_deep_link;
  gboolean deeplink_ready;
  gboolean start_silent;
  gboolean force_show;
  gboolean lang_zh;
  AppIndicatorApi app_ind_api;
  void* app_indicator;
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
  GtkStatusIcon* tray_icon;
#pragma GCC diagnostic pop
  GtkWidget* tray_menu;
  gboolean quit_requested;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

static void deliver_deep_link(MyApplication* self, const gchar* uri) {
  if (uri == nullptr || uri[0] == '\0') {
    return;
  }
  if (self->deeplink_ready && self->deeplink_channel != nullptr) {
    g_autoptr(FlValue) arg = fl_value_new_string(uri);
    fl_method_channel_invoke_method(self->deeplink_channel, "onDeepLink", arg,
                                    nullptr, nullptr, nullptr);
  } else {
    g_free(self->pending_deep_link);
    self->pending_deep_link = g_strdup(uri);
  }
}

static void deeplink_method_call_cb(FlMethodChannel* /*channel*/,
                                    FlMethodCall* method_call,
                                    gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  g_autoptr(FlMethodResponse) response = nullptr;

  if (std::strcmp(method, "getInitialDeepLink") == 0) {
    self->deeplink_ready = TRUE;
    if (self->pending_deep_link != nullptr) {
      g_autoptr(FlValue) result = fl_value_new_string(self->pending_deep_link);
      g_clear_pointer(&self->pending_deep_link, g_free);
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(result));
    } else {
      g_autoptr(FlValue) result = fl_value_new_null();
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(result));
    }
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }

  fl_method_call_respond(method_call, response, nullptr);
}

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  const bool has_tray = (self->app_indicator != nullptr) ||
                        (self->tray_icon != nullptr);
  if (!self->start_silent || !has_tray) {
    gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
  }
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
  const bool tray_ready =
      (self->app_indicator != nullptr) ||
      (self->tray_icon != nullptr && gtk_status_icon_is_embedded(self->tray_icon));
  if (!self->quit_requested && tray_ready) {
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
  if (self->app_indicator != nullptr || self->tray_icon != nullptr) {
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

  self->tray_menu = gtk_menu_new();
  g_object_ref_sink(self->tray_menu);
  GtkWidget* show_item = gtk_menu_item_new_with_label(
      self->lang_zh ? "显示 NodeDeck" : "Show NodeDeck");
  GtkWidget* separator = gtk_separator_menu_item_new();
  GtkWidget* quit_item = gtk_menu_item_new_with_label(
      self->lang_zh ? "退出 NodeDeck" : "Quit NodeDeck");

  g_signal_connect(show_item, "activate", G_CALLBACK(tray_menu_show_cb), self);
  g_signal_connect(quit_item, "activate", G_CALLBACK(tray_menu_quit_cb), self);

  gtk_menu_shell_append(GTK_MENU_SHELL(self->tray_menu), show_item);
  gtk_menu_shell_append(GTK_MENU_SHELL(self->tray_menu), separator);
  gtk_menu_shell_append(GTK_MENU_SHELL(self->tray_menu), quit_item);
  gtk_widget_show_all(self->tray_menu);

  // Prefer AppIndicator3 / StatusNotifierItem (works on Wayland & modern GNOME)
  if (load_app_indicator_api(&self->app_ind_api)) {
    const char* icon_arg = bundled_icon != nullptr ? bundled_icon : "nodedeck";
    self->app_indicator =
        self->app_ind_api.indicator_new("nodedeck", icon_arg, 0);
    if (self->app_indicator != nullptr) {
      if (self->app_ind_api.set_title) {
        self->app_ind_api.set_title(self->app_indicator, "NodeDeck");
      }
      if (self->app_ind_api.set_icon_full && bundled_icon != nullptr) {
        self->app_ind_api.set_icon_full(self->app_indicator, bundled_icon,
                                        "NodeDeck");
      }
      self->app_ind_api.set_menu(self->app_indicator, GTK_MENU(self->tray_menu));
      self->app_ind_api.set_status(self->app_indicator, 1 /* ACTIVE */);
      return;
    }
  }

  // Legacy X11 fallback via GtkStatusIcon
  if (bundled_icon != nullptr) {
    self->tray_icon = gtk_status_icon_new_from_file(bundled_icon);
  } else {
    self->tray_icon = gtk_status_icon_new_from_icon_name("network-workgroup");
  }

  gtk_status_icon_set_title(self->tray_icon, "NodeDeck");
  gtk_status_icon_set_tooltip_text(self->tray_icon, "NodeDeck");
  gtk_status_icon_set_visible(self->tray_icon, TRUE);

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
  gtk_window_set_icon_name(window, "nodedeck");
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

  bool settings_silent = false;
  bool settings_zh = true;
  read_linux_settings_hints(&settings_silent, &settings_zh);
  self->lang_zh = settings_zh ? TRUE : FALSE;
  if (!self->force_show && self->pending_deep_link == nullptr && settings_silent) {
    self->start_silent = TRUE;
  }

  setup_system_tray(self);
  g_signal_connect(window, "delete-event", G_CALLBACK(window_delete_event_cb),
                   self);
  g_signal_connect(window, "destroy", G_CALLBACK(window_destroy_cb), self);

  // Show the top-level window unless started silently with an active tray icon.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  const bool has_tray = (self->app_indicator != nullptr) ||
                        (self->tray_icon != nullptr);
  if (!self->start_silent || !has_tray) {
    gtk_widget_show(GTK_WIDGET(window));
  }
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));
  g_autoptr(FlPluginRegistrar) stream_texture_registrar =
      fl_plugin_registry_get_registrar_for_plugin(FL_PLUGIN_REGISTRY(view),
                                                  "StreamTexturePlugin");
  if (stream_texture_registrar != nullptr) {
    stream_texture_plugin_register_with_registrar(stream_texture_registrar);
  }

  g_clear_object(&self->deeplink_channel);
  self->deeplink_ready = FALSE;
  FlEngine* engine = fl_view_get_engine(view);
  if (engine != nullptr) {
    FlBinaryMessenger* messenger = fl_engine_get_binary_messenger(engine);
    g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
    self->deeplink_channel = fl_method_channel_new(
        messenger, kDeepLinkChannelName, FL_METHOD_CODEC(codec));
    fl_method_channel_set_method_call_handler(
        self->deeplink_channel, deeplink_method_call_cb, self, nullptr);
  }

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::command_line (single-instance primary + remote handoff).
static int my_application_command_line(GApplication* application,
                                       GApplicationCommandLine* command_line) {
  MyApplication* self = MY_APPLICATION(application);
  int argc = 0;
  gchar** argv = g_application_command_line_get_arguments(command_line, &argc);

  g_autofree gchar* deep_link = nullptr;
  if (argv != nullptr) {
    if (self->main_window == nullptr && self->dart_entrypoint_arguments == nullptr) {
      self->dart_entrypoint_arguments = g_strdupv(argv + 1);
    }
    for (int i = 1; i < argc; ++i) {
      if (argv[i] == nullptr) continue;
      if (std::strcmp(argv[i], "--silent") == 0 ||
          std::strcmp(argv[i], "--background") == 0) {
        self->start_silent = TRUE;
      } else if (std::strcmp(argv[i], "--show") == 0) {
        self->force_show = TRUE;
        self->start_silent = FALSE;
      } else if (g_ascii_strncasecmp(argv[i], "nodedeck://", 11) == 0) {
        g_free(deep_link);
        deep_link = g_strdup(argv[i]);
        self->force_show = TRUE;
        self->start_silent = FALSE;
      }
    }
    g_strfreev(argv);
  }

  g_application_activate(application);
  if (deep_link != nullptr) {
    deliver_deep_link(self, deep_link);
  }
  return 0;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
  gtk_window_set_default_icon_name("nodedeck");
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
  self->app_indicator = nullptr;
  if (self->app_ind_api.lib != nullptr) {
    dlclose(self->app_ind_api.lib);
    self->app_ind_api = AppIndicatorApi{};
  }
  g_clear_object(&self->deeplink_channel);
  g_clear_pointer(&self->pending_deep_link, g_free);
  self->deeplink_ready = FALSE;
  self->main_window = nullptr;
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->command_line = my_application_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID so X11 WM_CLASS and Wayland
  // app_id both match StartupWMClass=com.nodedeck.nodedeck_flutter in
  // nodedeck.desktop and GNOME/KDE docks bind the window to a single icon.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_HANDLES_COMMAND_LINE,
                                     nullptr));
}
