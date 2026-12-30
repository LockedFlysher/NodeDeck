#include "stream_texture_plugin.h"

#include <gtk/gtk.h>
#include <arpa/inet.h>
#include <cerrno>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <iomanip>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

namespace {

constexpr const char* kMethodChannelName = "com.nodedeck.app/stream_texture";
constexpr const char* kEventChannelName =
    "com.nodedeck.app/stream_texture/events";
constexpr uint32_t kMaxPayloadBytes = 128u * 1024u * 1024u;

uint32_t ReadU32LE(const uint8_t* ptr) {
  return static_cast<uint32_t>(ptr[0]) |
         (static_cast<uint32_t>(ptr[1]) << 8) |
         (static_cast<uint32_t>(ptr[2]) << 16) |
         (static_cast<uint32_t>(ptr[3]) << 24);
}

bool RecvExact(int fd, uint8_t* dst, size_t len) {
  size_t offset = 0;
  while (offset < len) {
    const ssize_t n = recv(fd, dst + offset, len - offset, 0);
    if (n == 0) return false;
    if (n < 0) {
      if (errno == EINTR) continue;
      return false;
    }
    offset += static_cast<size_t>(n);
  }
  return true;
}

bool RecvLine(int fd, std::string* out_line, size_t max_bytes) {
  out_line->clear();
  out_line->reserve(64);
  char ch = 0;
  while (out_line->size() < max_bytes) {
    const ssize_t n = recv(fd, &ch, 1, 0);
    if (n == 0) return false;
    if (n < 0) {
      if (errno == EINTR) continue;
      return false;
    }
    if (ch == '\n') return true;
    if (ch != '\r') out_line->push_back(ch);
  }
  return false;
}

bool SendAll(int fd, const uint8_t* data, size_t len) {
  size_t offset = 0;
  while (offset < len) {
    const ssize_t n = send(fd, data + offset, len - offset, MSG_NOSIGNAL);
    if (n <= 0) {
      if (n < 0 && errno == EINTR) continue;
      return false;
    }
    offset += static_cast<size_t>(n);
  }
  return true;
}

std::string GenerateHexToken(size_t num_bytes) {
  std::vector<uint8_t> buf(num_bytes);
  const int fd = open("/dev/urandom", O_RDONLY);
  if (fd < 0) return "";
  size_t got = 0;
  while (got < num_bytes) {
    const ssize_t n = read(fd, buf.data() + got, num_bytes - got);
    if (n <= 0) {
      if (n < 0 && errno == EINTR) continue;
      close(fd);
      return "";
    }
    got += static_cast<size_t>(n);
  }
  close(fd);

  static constexpr char kHex[] = "0123456789abcdef";
  std::string out;
  out.reserve(num_bytes * 2);
  for (uint8_t b : buf) {
    out.push_back(kHex[(b >> 4) & 0x0F]);
    out.push_back(kHex[b & 0x0F]);
  }
  return out;
}

bool ConstantTimeEquals(const std::string& a, const std::string& b) {
  if (a.size() != b.size()) return false;
  uint8_t diff = 0;
  for (size_t i = 0; i < a.size(); ++i) {
    diff |= static_cast<uint8_t>(a[i]) ^ static_cast<uint8_t>(b[i]);
  }
  return diff == 0;
}

void EscapeJsonString(const std::string& input, std::ostringstream& out) {
  out << '"';
  for (unsigned char c : input) {
    switch (c) {
      case '"':
        out << "\\\"";
        break;
      case '\\':
        out << "\\\\";
        break;
      case '\b':
        out << "\\b";
        break;
      case '\f':
        out << "\\f";
        break;
      case '\n':
        out << "\\n";
        break;
      case '\r':
        out << "\\r";
        break;
      case '\t':
        out << "\\t";
        break;
      default:
        if (c < 0x20) {
          char buf[8];
          std::snprintf(buf, sizeof(buf), "\\u%04x",
                        static_cast<unsigned int>(c));
          out << buf;
        } else {
          out << static_cast<char>(c);
        }
        break;
    }
  }
  out << '"';
}

void SerializeFlValue(FlValue* value, std::ostringstream& out) {
  if (value == nullptr) {
    out << "null";
    return;
  }
  switch (fl_value_get_type(value)) {
    case FL_VALUE_TYPE_NULL:
      out << "null";
      break;
    case FL_VALUE_TYPE_BOOL:
      out << (fl_value_get_bool(value) ? "true" : "false");
      break;
    case FL_VALUE_TYPE_INT:
      out << fl_value_get_int(value);
      break;
    case FL_VALUE_TYPE_FLOAT: {
      const double d = fl_value_get_float(value);
      if (std::isfinite(d)) {
        out << std::setprecision(15) << d;
      } else {
        out << "0";
      }
      break;
    }
    case FL_VALUE_TYPE_STRING: {
      const gchar* s = fl_value_get_string(value);
      EscapeJsonString(s != nullptr ? std::string(s) : std::string(), out);
      break;
    }
    case FL_VALUE_TYPE_LIST: {
      out << '[';
      const size_t len = fl_value_get_length(value);
      for (size_t i = 0; i < len; ++i) {
        if (i > 0) out << ',';
        SerializeFlValue(fl_value_get_list_value(value, i), out);
      }
      out << ']';
      break;
    }
    case FL_VALUE_TYPE_MAP: {
      out << '{';
      const size_t len = fl_value_get_length(value);
      for (size_t i = 0; i < len; ++i) {
        if (i > 0) out << ',';
        FlValue* k = fl_value_get_map_key(value, i);
        FlValue* v = fl_value_get_map_value(value, i);
        const gchar* ks = (k != nullptr && fl_value_get_type(k) == FL_VALUE_TYPE_STRING)
                              ? fl_value_get_string(k)
                              : "";
        EscapeJsonString(ks != nullptr ? std::string(ks) : std::string(), out);
        out << ':';
        SerializeFlValue(v, out);
      }
      out << '}';
      break;
    }
    default:
      out << "null";
      break;
  }
}

}  // namespace

// ---------------------------------------------------------------------------
// FlPixelBufferTexture GObject Subclass
// ---------------------------------------------------------------------------

struct NdPixelBufferState {
  std::mutex mutex;
  std::vector<uint8_t> staging_rgba;
  std::vector<uint8_t> render_rgba;
  uint32_t staging_width = 0;
  uint32_t staging_height = 0;
  uint32_t render_width = 0;
  uint32_t render_height = 0;
  bool dirty = false;
};

#define ND_TYPE_STREAM_PIXEL_BUFFER_TEXTURE \
  (nd_stream_pixel_buffer_texture_get_type())
G_DECLARE_FINAL_TYPE(NdStreamPixelBufferTexture,
                     nd_stream_pixel_buffer_texture,
                     ND,
                     STREAM_PIXEL_BUFFER_TEXTURE,
                     FlPixelBufferTexture)

struct _NdStreamPixelBufferTexture {
  FlPixelBufferTexture parent_instance;
  NdPixelBufferState* state;
};

G_DEFINE_TYPE(NdStreamPixelBufferTexture,
              nd_stream_pixel_buffer_texture,
              fl_pixel_buffer_texture_get_type())

static gboolean nd_stream_pixel_buffer_texture_copy_pixels(
    FlPixelBufferTexture* texture,
    const uint8_t** out_buffer,
    uint32_t* width,
    uint32_t* height,
    GError** /*error*/) {
  NdStreamPixelBufferTexture* self = ND_STREAM_PIXEL_BUFFER_TEXTURE(texture);
  if (self->state == nullptr) {
    return FALSE;
  }

  std::lock_guard<std::mutex> lock(self->state->mutex);
  if (self->state->dirty && !self->state->staging_rgba.empty()) {
    self->state->render_rgba.swap(self->state->staging_rgba);
    self->state->render_width = self->state->staging_width;
    self->state->render_height = self->state->staging_height;
    self->state->dirty = false;
  }

  if (self->state->render_rgba.empty() || self->state->render_width == 0 ||
      self->state->render_height == 0) {
    return FALSE;
  }

  *out_buffer = self->state->render_rgba.data();
  *width = self->state->render_width;
  *height = self->state->render_height;
  return TRUE;
}

static void nd_stream_pixel_buffer_texture_finalize(GObject* object) {
  NdStreamPixelBufferTexture* self = ND_STREAM_PIXEL_BUFFER_TEXTURE(object);
  delete self->state;
  self->state = nullptr;
  G_OBJECT_CLASS(nd_stream_pixel_buffer_texture_parent_class)->finalize(object);
}

static void nd_stream_pixel_buffer_texture_class_init(
    NdStreamPixelBufferTextureClass* klass) {
  FL_PIXEL_BUFFER_TEXTURE_CLASS(klass)->copy_pixels =
      nd_stream_pixel_buffer_texture_copy_pixels;
  G_OBJECT_CLASS(klass)->finalize = nd_stream_pixel_buffer_texture_finalize;
}

static void nd_stream_pixel_buffer_texture_init(
    NdStreamPixelBufferTexture* self) {
  self->state = new NdPixelBufferState();
}

static NdStreamPixelBufferTexture* nd_stream_pixel_buffer_texture_new() {
  return ND_STREAM_PIXEL_BUFFER_TEXTURE(
      g_object_new(ND_TYPE_STREAM_PIXEL_BUFFER_TEXTURE, nullptr));
}

static void nd_stream_pixel_buffer_texture_update_bgra(
    NdStreamPixelBufferTexture* self,
    uint32_t width,
    uint32_t height,
    uint32_t stride,
    const uint8_t* bgra) {
  if (self == nullptr || self->state == nullptr) return;
  const size_t pixel_bytes =
      static_cast<size_t>(width) * static_cast<size_t>(height) * 4u;

  std::vector<uint8_t> rgba(pixel_bytes);
  for (uint32_t y = 0; y < height; ++y) {
    const uint8_t* src_row = bgra + static_cast<size_t>(y) * stride;
    uint8_t* dst_row = rgba.data() + static_cast<size_t>(y) * width * 4u;
    for (uint32_t x = 0; x < width; ++x) {
      const size_t i = static_cast<size_t>(x) * 4u;
      dst_row[i + 0] = src_row[i + 2];  // R
      dst_row[i + 1] = src_row[i + 1];  // G
      dst_row[i + 2] = src_row[i + 0];  // B
      dst_row[i + 3] = src_row[i + 3];  // A
    }
  }

  std::lock_guard<std::mutex> lock(self->state->mutex);
  self->state->staging_rgba.swap(rgba);
  self->state->staging_width = width;
  self->state->staging_height = height;
  self->state->dirty = true;
}

// ---------------------------------------------------------------------------
// StreamTexturePlugin GObject
// ---------------------------------------------------------------------------

struct StreamTexturePluginState {
  std::mutex state_mutex;
  std::mutex write_mutex;
  std::mutex event_mutex;
  std::atomic<uint64_t> generation{0};
  int listen_fd = -1;
  int client_fd = -1;
  bool event_listening = false;
  bool pointer_locked = false;
  guint pointer_lock_timer_id = 0;
  GdkWindow* locked_window = nullptr;
  GdkSeat* locked_seat = nullptr;
  GdkDevice* locked_pointer = nullptr;
  int lock_center_x = 0;
  int lock_center_y = 0;
  std::thread worker_thread;
};

#define ND_TYPE_STREAM_TEXTURE_PLUGIN (nd_stream_texture_plugin_get_type())
G_DECLARE_FINAL_TYPE(NdStreamTexturePlugin,
                     nd_stream_texture_plugin,
                     ND,
                     STREAM_TEXTURE_PLUGIN,
                     GObject)

struct _NdStreamTexturePlugin {
  GObject parent_instance;
  FlTextureRegistrar* texture_registrar;
  FlMethodChannel* method_channel;
  FlEventChannel* event_channel;
  NdStreamPixelBufferTexture* texture;
  StreamTexturePluginState* impl;
};

G_DEFINE_TYPE(NdStreamTexturePlugin, nd_stream_texture_plugin, G_TYPE_OBJECT)

struct MainLoopEventDispatch {
  NdStreamTexturePlugin* plugin;
  std::string type;
  std::string json;
  std::string reason;
};

static gboolean emit_event_on_main_loop(gpointer user_data) {
  auto* payload = static_cast<MainLoopEventDispatch*>(user_data);
  NdStreamTexturePlugin* self = payload->plugin;

  bool listening = false;
  if (self->impl != nullptr) {
    std::lock_guard<std::mutex> lock(self->impl->event_mutex);
    listening = self->impl->event_listening;
  }

  if (listening && self->event_channel != nullptr) {
    g_autoptr(FlValue) map = fl_value_new_map();
    fl_value_set_string_take(map, "type",
                             fl_value_new_string(payload->type.c_str()));
    if (!payload->json.empty()) {
      fl_value_set_string_take(map, "json",
                               fl_value_new_string(payload->json.c_str()));
    }
    if (!payload->reason.empty()) {
      fl_value_set_string_take(map, "reason",
                               fl_value_new_string(payload->reason.c_str()));
    }
    fl_event_channel_send(self->event_channel, map, nullptr, nullptr);
  }

  g_object_unref(self);
  delete payload;
  return G_SOURCE_REMOVE;
}

static void schedule_event(NdStreamTexturePlugin* self,
                           const std::string& type,
                           const std::string& json = "",
                           const std::string& reason = "") {
  auto* dispatch = new MainLoopEventDispatch{
      ND_STREAM_TEXTURE_PLUGIN(g_object_ref(self)),
      type,
      json,
      reason,
  };
  g_idle_add(emit_event_on_main_loop, dispatch);
}

static bool send_control_json(NdStreamTexturePlugin* self,
                              const std::string& json_payload) {
  if (self == nullptr || self->impl == nullptr) return false;

  std::lock_guard<std::mutex> write_lock(self->impl->write_mutex);
  int fd = -1;
  {
    std::lock_guard<std::mutex> lock(self->impl->state_mutex);
    fd = self->impl->client_fd;
  }
  if (fd < 0) return false;

  const uint32_t len = static_cast<uint32_t>(json_payload.size());
  std::vector<uint8_t> packet;
  packet.reserve(9 + json_payload.size());
  packet.push_back('N');
  packet.push_back('D');
  packet.push_back('F');
  packet.push_back('R');
  packet.push_back(3);
  packet.push_back(static_cast<uint8_t>(len & 0xFF));
  packet.push_back(static_cast<uint8_t>((len >> 8) & 0xFF));
  packet.push_back(static_cast<uint8_t>((len >> 16) & 0xFF));
  packet.push_back(static_cast<uint8_t>((len >> 24) & 0xFF));
  packet.insert(packet.end(), json_payload.begin(), json_payload.end());

  return SendAll(fd, packet.data(), packet.size());
}

static void set_pointer_lock(NdStreamTexturePlugin* self,
                             bool locked,
                             bool emit_event);

static gboolean pointer_lock_tick_cb(gpointer user_data) {
  NdStreamTexturePlugin* self = ND_STREAM_TEXTURE_PLUGIN(user_data);
  if (self == nullptr || self->impl == nullptr || !self->impl->pointer_locked) {
    if (self != nullptr && self->impl != nullptr) {
      self->impl->pointer_lock_timer_id = 0;
    }
    return G_SOURCE_REMOVE;
  }
  if (self->impl->locked_window == nullptr ||
      self->impl->locked_pointer == nullptr ||
      !gdk_window_is_visible(self->impl->locked_window)) {
    set_pointer_lock(self, false, true);
    return G_SOURCE_REMOVE;
  }
  gint rx = 0;
  gint ry = 0;
  gdk_device_get_position(self->impl->locked_pointer, nullptr, &rx, &ry);
  const int dx = rx - self->impl->lock_center_x;
  const int dy = ry - self->impl->lock_center_y;
  if (dx != 0 || dy != 0) {
    GdkScreen* screen = gdk_window_get_screen(self->impl->locked_window);
    if (screen != nullptr) {
      gdk_device_warp(self->impl->locked_pointer, screen,
                      self->impl->lock_center_x, self->impl->lock_center_y);
    }
    std::ostringstream oss;
    oss << "{\"op\":\"mouse_rel\",\"dx\":" << dx << ",\"dy\":" << dy << "}";
    send_control_json(self, oss.str());
  }
  return G_SOURCE_CONTINUE;
}

static void set_pointer_lock(NdStreamTexturePlugin* self,
                             bool locked,
                             bool emit_event) {
  if (self == nullptr || self->impl == nullptr) return;
  if (locked) {
    if (self->impl->pointer_locked) return;
    GdkDisplay* display = gdk_display_get_default();
    if (display == nullptr) return;
    GdkSeat* seat = gdk_display_get_default_seat(display);
    if (seat == nullptr) return;
    GdkDevice* pointer = gdk_seat_get_pointer(seat);
    if (pointer == nullptr) return;
    GdkWindow* win = gdk_device_get_window_at_position(pointer, nullptr, nullptr);
    if (win != nullptr) {
      win = gdk_window_get_toplevel(win);
    }
    if (win == nullptr) return;

    gint ox = 0, oy = 0;
    gdk_window_get_origin(win, &ox, &oy);
    const int w = gdk_window_get_width(win);
    const int h = gdk_window_get_height(win);
    if (w <= 0 || h <= 0) return;

    GdkCursor* blank = gdk_cursor_new_for_display(display, GDK_BLANK_CURSOR);
    GdkGrabStatus status = gdk_seat_grab(
        seat, win, GDK_SEAT_CAPABILITY_POINTER, FALSE, blank, nullptr, nullptr,
        nullptr);
    if (blank != nullptr) g_object_unref(blank);
    if (status != GDK_GRAB_SUCCESS) return;

    self->impl->locked_window = GDK_WINDOW(g_object_ref(win));
    self->impl->locked_seat = seat;
    self->impl->locked_pointer = pointer;
    self->impl->lock_center_x = ox + w / 2;
    self->impl->lock_center_y = oy + h / 2;
    self->impl->pointer_locked = true;
    GdkScreen* screen = gdk_window_get_screen(win);
    if (screen != nullptr) {
      gdk_device_warp(pointer, screen, self->impl->lock_center_x,
                      self->impl->lock_center_y);
    }
    self->impl->pointer_lock_timer_id =
        g_timeout_add(4, pointer_lock_tick_cb, self);
  } else {
    const bool was_locked = self->impl->pointer_locked;
    self->impl->pointer_locked = false;
    if (self->impl->pointer_lock_timer_id != 0) {
      g_source_remove(self->impl->pointer_lock_timer_id);
      self->impl->pointer_lock_timer_id = 0;
    }
    if (self->impl->locked_seat != nullptr) {
      gdk_seat_ungrab(self->impl->locked_seat);
      self->impl->locked_seat = nullptr;
    }
    self->impl->locked_pointer = nullptr;
    if (self->impl->locked_window != nullptr) {
      g_object_unref(self->impl->locked_window);
      self->impl->locked_window = nullptr;
    }
    if (emit_event && was_locked) {
      schedule_event(self, "pointer_lock", "{\"locked\":false}");
    }
  }
}

static void teardown_session(NdStreamTexturePlugin* self,
                             bool send_stop_packet) {
  set_pointer_lock(self, false, false);
  if (self == nullptr || self->impl == nullptr) return;
  if (send_stop_packet) {
    send_control_json(self, "{\"op\":\"stop\"}");
  }

  self->impl->generation.fetch_add(1);

  int old_listen = -1;
  int old_client = -1;
  {
    std::lock_guard<std::mutex> lock(self->impl->state_mutex);
    old_listen = self->impl->listen_fd;
    self->impl->listen_fd = -1;
    old_client = self->impl->client_fd;
    self->impl->client_fd = -1;
  }

  if (old_client >= 0) {
    // Unblock worker_thread via shutdown only; handle_client_socket closes sock once before returning.
    shutdown(old_client, SHUT_RDWR);
  }
  if (old_listen >= 0) {
    shutdown(old_listen, SHUT_RDWR);
    close(old_listen);
  }

  if (self->impl->worker_thread.joinable()) {
    self->impl->worker_thread.join();
  }

  if (self->texture != nullptr) {
    if (self->texture_registrar != nullptr) {
      fl_texture_registrar_unregister_texture(self->texture_registrar,
                                              FL_TEXTURE(self->texture));
    }
    g_clear_object(&self->texture);
  }
}

static bool handle_client_socket(NdStreamTexturePlugin* self,
                                 uint64_t generation,
                                 int sock,
                                 const std::string& expected_token) {
  std::string auth_line;
  if (!RecvLine(sock, &auth_line, 256)) {
    close(sock);
    return false;
  }

  const std::string expected_line = "AUTH " + expected_token;
  if (!ConstantTimeEquals(auth_line, expected_line)) {
    close(sock);
    return false;
  }

  const char ok_resp[] = "OK\n";
  if (!SendAll(sock, reinterpret_cast<const uint8_t*>(ok_resp), 3)) {
    close(sock);
    return false;
  }

  {
    std::lock_guard<std::mutex> lock(self->impl->state_mutex);
    if (self->impl->generation.load() != generation) {
      close(sock);
      return true;
    }
    self->impl->client_fd = sock;
  }

  schedule_event(self, "connected");

  uint8_t header[9];
  std::vector<uint8_t> payload;
  std::string reason = "closed";

  while (self->impl->generation.load() == generation) {
    if (!RecvExact(sock, header, 9)) {
      reason = "closed";
      break;
    }
    if (header[0] != 'N' || header[1] != 'D' || header[2] != 'F' ||
        header[3] != 'R') {
      reason = "invalid_magic";
      break;
    }

    const uint8_t kind = header[4];
    const uint32_t payload_len = ReadU32LE(header + 5);
    if (payload_len > kMaxPayloadBytes) {
      reason = "invalid_payload_length";
      break;
    }

    if (payload.size() < payload_len) {
      payload.resize(payload_len);
    }
    if (payload_len > 0 && !RecvExact(sock, payload.data(), payload_len)) {
      reason = "truncated_payload";
      break;
    }

    if (kind == 1) {
      if (payload_len >= 12 && self->texture != nullptr &&
          self->texture_registrar != nullptr) {
        const uint32_t width = ReadU32LE(payload.data());
        const uint32_t height = ReadU32LE(payload.data() + 4);
        const uint32_t stride = ReadU32LE(payload.data() + 8);
        const uint64_t needed =
            12ull + static_cast<uint64_t>(height) * static_cast<uint64_t>(stride);
        if (width > 0 && width <= 16384 && height > 0 && height <= 16384 &&
            stride >= width * 4 && payload_len >= needed) {
          nd_stream_pixel_buffer_texture_update_bgra(
              self->texture, width, height, stride, payload.data() + 12);
          if (self->impl->generation.load() == generation) {
            fl_texture_registrar_mark_texture_frame_available(
                self->texture_registrar, FL_TEXTURE(self->texture));
          }
        }
      }
    } else if (kind == 2) {
      std::string json_str(reinterpret_cast<const char*>(payload.data()),
                           payload_len);
      schedule_event(self, "telemetry", json_str);
    }
  }

  bool should_emit_disconnect = false;
  {
    std::lock_guard<std::mutex> write_lock(self->impl->write_mutex);
    {
      std::lock_guard<std::mutex> lock(self->impl->state_mutex);
      if (self->impl->client_fd == sock) {
        self->impl->client_fd = -1;
        should_emit_disconnect = (self->impl->generation.load() == generation);
      }
    }
    close(sock);
  }

  if (should_emit_disconnect) {
    schedule_event(self, "disconnected", "", reason);
  }
  return true;
}

static void worker_loop(NdStreamTexturePlugin* self,
                        uint64_t generation,
                        int listen_fd,
                        std::string expected_token) {
  while (self->impl->generation.load() == generation) {
    sockaddr_in peer{};
    socklen_t peer_len = sizeof(peer);
    const int client_fd =
        accept(listen_fd, reinterpret_cast<sockaddr*>(&peer), &peer_len);
    if (client_fd < 0) {
      if (errno == EINTR) continue;
      break;
    }

    int yes = 1;
    setsockopt(client_fd, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));

    const bool authenticated =
        handle_client_socket(self, generation, client_fd, expected_token);
    if (authenticated) {
      break;
    }
  }
}

static FlMethodResponse* handle_create_session(NdStreamTexturePlugin* self) {
  teardown_session(self, false);

  const std::string token = GenerateHexToken(16);
  if (token.empty()) {
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        "RNG_FAILED", "Failed to read /dev/urandom for session token",
        nullptr));
  }

  const int listen_fd = socket(AF_INET, SOCK_STREAM, 0);
  if (listen_fd < 0) {
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        "SOCKET_FAILED", "Failed to create loopback TCP socket", nullptr));
  }

  int yes = 1;
  setsockopt(listen_fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

  sockaddr_in addr{};
  addr.sin_family = AF_INET;
  addr.sin_port = htons(0);
  inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr);

  if (bind(listen_fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0 ||
      listen(listen_fd, 4) != 0) {
    close(listen_fd);
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        "SOCKET_FAILED", "Failed to bind/listen on 127.0.0.1:0", nullptr));
  }

  sockaddr_in bound{};
  socklen_t bound_len = sizeof(bound);
  if (getsockname(listen_fd, reinterpret_cast<sockaddr*>(&bound), &bound_len) !=
      0) {
    close(listen_fd);
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        "SOCKET_FAILED", "getsockname failed", nullptr));
  }
  const int bound_port = static_cast<int>(ntohs(bound.sin_port));

  NdStreamPixelBufferTexture* texture = nd_stream_pixel_buffer_texture_new();
  if (!fl_texture_registrar_register_texture(self->texture_registrar,
                                             FL_TEXTURE(texture))) {
    g_object_unref(texture);
    close(listen_fd);
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        "TEXTURE_FAILED", "Failed to register FlPixelBufferTexture", nullptr));
  }

  const int64_t tid = fl_texture_get_id(FL_TEXTURE(texture));
  self->texture = texture;

  const uint64_t gen = self->impl->generation.fetch_add(1) + 1;
  {
    std::lock_guard<std::mutex> lock(self->impl->state_mutex);
    self->impl->listen_fd = listen_fd;
    self->impl->client_fd = -1;
  }

  self->impl->worker_thread =
      std::thread(worker_loop, self, gen, listen_fd, token);

  g_autoptr(FlValue) result = fl_value_new_map();
  fl_value_set_string_take(result, "textureId", fl_value_new_int(tid));
  fl_value_set_string_take(result, "port", fl_value_new_int(bound_port));
  fl_value_set_string_take(result, "token", fl_value_new_string(token.c_str()));
  fl_value_set_string_take(result, "supported", fl_value_new_bool(TRUE));

  return FL_METHOD_RESPONSE(fl_method_success_response_new(result));
}

static void method_call_cb(FlMethodChannel* /*channel*/,
                           FlMethodCall* method_call,
                           gpointer user_data) {
  NdStreamTexturePlugin* self = ND_STREAM_TEXTURE_PLUGIN(user_data);
  const gchar* method = fl_method_call_get_name(method_call);

  g_autoptr(FlMethodResponse) response = nullptr;
  if (strcmp(method, "createSession") == 0) {
    response = handle_create_session(self);
  } else if (strcmp(method, "setPointerLock") == 0) {
    bool locked = false;
    FlValue* args = fl_method_call_get_args(method_call);
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* lv = fl_value_lookup_string(args, "locked");
      if (lv != nullptr && fl_value_get_type(lv) == FL_VALUE_TYPE_BOOL) {
        locked = fl_value_get_bool(lv) == TRUE;
      }
    }
    set_pointer_lock(self, locked, false);
    g_autoptr(FlValue) val =
        fl_value_new_bool(self->impl->pointer_locked ? TRUE : FALSE);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
  } else if (strcmp(method, "sendInput") == 0) {
    FlValue* args = fl_method_call_get_args(method_call);
    if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "INVALID_ARGS", "sendInput expects a map argument", nullptr));
    } else {
      std::ostringstream oss;
      SerializeFlValue(args, oss);
      const bool ok = send_control_json(self, oss.str());
      g_autoptr(FlValue) val = fl_value_new_bool(ok ? TRUE : FALSE);
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
    }
  } else if (strcmp(method, "destroySession") == 0) {
    bool skip_teardown = false;
    FlValue* args = fl_method_call_get_args(method_call);
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* tid_val = fl_value_lookup_string(args, "textureId");
      if (tid_val != nullptr && fl_value_get_type(tid_val) == FL_VALUE_TYPE_INT) {
        const int64_t req_tid = fl_value_get_int(tid_val);
        if (self->texture != nullptr) {
          const int64_t cur_tid = fl_texture_get_id(FL_TEXTURE(self->texture));
          if (cur_tid != req_tid) {
            skip_teardown = true;
          }
        }
      }
    }
    if (!skip_teardown) {
      teardown_session(self, true);
    }
    g_autoptr(FlValue) val = fl_value_new_bool(TRUE);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }

  fl_method_call_respond(method_call, response, nullptr);
}

static FlMethodErrorResponse* event_listen_cb(FlEventChannel* /*channel*/,
                                              FlValue* /*args*/,
                                              gpointer user_data) {
  NdStreamTexturePlugin* self = ND_STREAM_TEXTURE_PLUGIN(user_data);
  if (self->impl != nullptr) {
    std::lock_guard<std::mutex> lock(self->impl->event_mutex);
    self->impl->event_listening = true;
  }
  return nullptr;
}

static FlMethodErrorResponse* event_cancel_cb(FlEventChannel* /*channel*/,
                                              FlValue* /*args*/,
                                              gpointer user_data) {
  NdStreamTexturePlugin* self = ND_STREAM_TEXTURE_PLUGIN(user_data);
  if (self->impl != nullptr) {
    std::lock_guard<std::mutex> lock(self->impl->event_mutex);
    self->impl->event_listening = false;
  }
  return nullptr;
}

static void nd_stream_texture_plugin_dispose(GObject* object) {
  NdStreamTexturePlugin* self = ND_STREAM_TEXTURE_PLUGIN(object);
  teardown_session(self, false);
  g_clear_object(&self->method_channel);
  g_clear_object(&self->event_channel);
  g_clear_object(&self->texture_registrar);
  delete self->impl;
  self->impl = nullptr;
  G_OBJECT_CLASS(nd_stream_texture_plugin_parent_class)->dispose(object);
}

static void nd_stream_texture_plugin_class_init(
    NdStreamTexturePluginClass* klass) {
  G_OBJECT_CLASS(klass)->dispose = nd_stream_texture_plugin_dispose;
}

static void nd_stream_texture_plugin_init(NdStreamTexturePlugin* self) {
  self->impl = new StreamTexturePluginState();
}

void stream_texture_plugin_register_with_registrar(
    FlPluginRegistrar* registrar) {
  NdStreamTexturePlugin* plugin = ND_STREAM_TEXTURE_PLUGIN(
      g_object_new(ND_TYPE_STREAM_TEXTURE_PLUGIN, nullptr));

  plugin->texture_registrar = FL_TEXTURE_REGISTRAR(
      g_object_ref(fl_plugin_registrar_get_texture_registrar(registrar)));

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  plugin->method_channel = fl_method_channel_new(
      fl_plugin_registrar_get_messenger(registrar), kMethodChannelName,
      FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      plugin->method_channel, method_call_cb, g_object_ref(plugin),
      g_object_unref);

  plugin->event_channel = fl_event_channel_new(
      fl_plugin_registrar_get_messenger(registrar), kEventChannelName,
      FL_METHOD_CODEC(codec));
  fl_event_channel_set_stream_handlers(
      plugin->event_channel, event_listen_cb, event_cancel_cb,
      g_object_ref(plugin), g_object_unref);

  g_object_unref(plugin);
}
