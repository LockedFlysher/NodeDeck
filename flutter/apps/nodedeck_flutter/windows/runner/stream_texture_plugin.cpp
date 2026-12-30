#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <bcrypt.h>

#include "stream_texture_plugin.h"

#include <flutter/event_stream_handler_functions.h>
#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <iomanip>
#include <sstream>

namespace {

constexpr const char* kMethodChannelName = "com.nodedeck.app/stream_texture";
constexpr const char* kEventChannelName = "com.nodedeck.app/stream_texture/events";
constexpr uint32_t kMaxPayloadBytes = 128u * 1024u * 1024u;
constexpr uintptr_t kInvalidSocketVal = static_cast<uintptr_t>(INVALID_SOCKET);
constexpr UINT kDrainEventsMsg = WM_APP + 101;
constexpr const wchar_t* kDispatchWindowClass = L"NodeDeckStreamTextureEventDispatch";

LRESULT CALLBACK DispatchWndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
  if (msg == kDrainEventsMsg) {
    auto* fn = reinterpret_cast<void (*)(void*)>(wp);
    auto* ctx = reinterpret_cast<void*>(lp);
    if (fn && ctx) {
      fn(ctx);
    }
    return 0;
  }
  return DefWindowProcW(hwnd, msg, wp, lp);
}

inline SOCKET ToSocket(uintptr_t s) { return static_cast<SOCKET>(s); }
inline uintptr_t FromSocket(SOCKET s) { return static_cast<uintptr_t>(s); }

uint32_t ReadU32LE(const uint8_t* ptr) {
  return static_cast<uint32_t>(ptr[0]) |
         (static_cast<uint32_t>(ptr[1]) << 8) |
         (static_cast<uint32_t>(ptr[2]) << 16) |
         (static_cast<uint32_t>(ptr[3]) << 24);
}

bool RecvExact(SOCKET sock, uint8_t* dst, size_t len) {
  size_t offset = 0;
  while (offset < len) {
    const int chunk = static_cast<int>(
        std::min<size_t>(len - offset, static_cast<size_t>(1 << 20)));
    const int n = recv(sock, reinterpret_cast<char*>(dst + offset), chunk, 0);
    if (n <= 0) {
      return false;
    }
    offset += static_cast<size_t>(n);
  }
  return true;
}

bool RecvLine(SOCKET sock, std::string* out_line, size_t max_bytes) {
  out_line->clear();
  out_line->reserve(64);
  char ch = 0;
  while (out_line->size() < max_bytes) {
    const int n = recv(sock, &ch, 1, 0);
    if (n <= 0) {
      return false;
    }
    if (ch == '\n') {
      return true;
    }
    if (ch != '\r') {
      out_line->push_back(ch);
    }
  }
  return false;
}

bool SendAll(SOCKET sock, const uint8_t* data, size_t len) {
  size_t offset = 0;
  while (offset < len) {
    const int chunk = static_cast<int>(
        std::min<size_t>(len - offset, static_cast<size_t>(1 << 20)));
    const int n = send(sock, reinterpret_cast<const char*>(data + offset), chunk, 0);
    if (n <= 0) {
      return false;
    }
    offset += static_cast<size_t>(n);
  }
  return true;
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
          std::snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned int>(c));
          out << buf;
        } else {
          out << static_cast<char>(c);
        }
        break;
    }
  }
  out << '"';
}

void SerializeEncodable(const flutter::EncodableValue& value,
                        std::ostringstream& out) {
  if (value.IsNull()) {
    out << "null";
  } else if (const auto* b = std::get_if<bool>(&value)) {
    out << (*b ? "true" : "false");
  } else if (const auto* i32 = std::get_if<int32_t>(&value)) {
    out << *i32;
  } else if (const auto* i64 = std::get_if<int64_t>(&value)) {
    out << *i64;
  } else if (const auto* d = std::get_if<double>(&value)) {
    if (std::isfinite(*d)) {
      out << std::setprecision(15) << *d;
    } else {
      out << "0";
    }
  } else if (const auto* s = std::get_if<std::string>(&value)) {
    EscapeJsonString(*s, out);
  } else if (const auto* list = std::get_if<flutter::EncodableList>(&value)) {
    out << '[';
    for (size_t i = 0; i < list->size(); ++i) {
      if (i > 0) out << ',';
      SerializeEncodable((*list)[i], out);
    }
    out << ']';
  } else if (const auto* map = std::get_if<flutter::EncodableMap>(&value)) {
    out << '{';
    bool first = true;
    for (const auto& kv : *map) {
      if (!first) out << ',';
      first = false;
      if (const auto* key_str = std::get_if<std::string>(&kv.first)) {
        EscapeJsonString(*key_str, out);
      } else {
        EscapeJsonString("", out);
      }
      out << ':';
      SerializeEncodable(kv.second, out);
    }
    out << '}';
  } else {
    out << "null";
  }
}

}  // namespace

void StreamTexturePlugin::RegisterWithRegistrar(
    flutter::PluginRegistrarWindows* registrar) {
  auto plugin = std::make_unique<StreamTexturePlugin>(registrar);
  registrar->AddPlugin(std::move(plugin));
}

StreamTexturePlugin::StreamTexturePlugin(
    flutter::PluginRegistrarWindows* registrar)
    : registrar_(registrar),
      texture_registrar_(registrar->texture_registrar()),
      listen_socket_(kInvalidSocketVal),
      client_socket_(kInvalidSocketVal) {
  WSADATA wsa_data{};
  if (WSAStartup(MAKEWORD(2, 2), &wsa_data) == 0) {
    wsa_initialized_ = true;
  }
  ui_thread_id_ = GetCurrentThreadId();
  InitDispatchWindow();

  method_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          registrar_->messenger(), kMethodChannelName,
          &flutter::StandardMethodCodec::GetInstance());

  method_channel_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
        HandleMethodCall(call, std::move(result));
      });

  event_channel_ =
      std::make_unique<flutter::EventChannel<flutter::EncodableValue>>(
          registrar_->messenger(), kEventChannelName,
          &flutter::StandardMethodCodec::GetInstance());

  auto handler = std::make_unique<
      flutter::StreamHandlerFunctions<flutter::EncodableValue>>(
      [this](const flutter::EncodableValue* /*arguments*/,
             std::unique_ptr<flutter::EventSink<flutter::EncodableValue>>&&
                 events)
          -> std::unique_ptr<
              flutter::StreamHandlerError<flutter::EncodableValue>> {
        std::lock_guard<std::mutex> lock(event_mutex_);
        event_sink_ = std::move(events);
        return nullptr;
      },
      [this](const flutter::EncodableValue* /*arguments*/)
          -> std::unique_ptr<
              flutter::StreamHandlerError<flutter::EncodableValue>> {
        std::lock_guard<std::mutex> lock(event_mutex_);
        event_sink_.reset();
        return nullptr;
      });
  event_channel_->SetStreamHandler(std::move(handler));
}

StreamTexturePlugin::~StreamTexturePlugin() {
  TeardownSession(false);
  DestroyDispatchWindow();
  if (wsa_initialized_) {
    WSACleanup();
    wsa_initialized_ = false;
  }
}

void StreamTexturePlugin::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& method_call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string& method = method_call.method_name();
  if (method == "createSession") {
    HandleCreateSession(std::move(result));
  } else if (method == "setPointerLock") {
    bool locked = false;
    if (const auto* args =
            std::get_if<flutter::EncodableMap>(method_call.arguments())) {
      auto it = args->find(flutter::EncodableValue("locked"));
      if (it != args->end()) {
        if (const auto* b = std::get_if<bool>(&it->second)) {
          locked = *b;
        }
      }
    }
    SetPointerLock(locked, false);
    result->Success(flutter::EncodableValue(pointer_locked_.load()));
  } else if (method == "sendInput") {
    if (!method_call.arguments()) {
      result->Error("INVALID_ARGS", "sendInput expects a map argument");
      return;
    }
    const std::string json = EncodeEncodableToJson(*method_call.arguments());
    const bool ok = SendControlJson(json);
    result->Success(flutter::EncodableValue(ok));
  } else if (method == "destroySession") {
    if (const auto* args = std::get_if<flutter::EncodableMap>(method_call.arguments())) {
      auto it = args->find(flutter::EncodableValue("textureId"));
      if (it != args->end()) {
        int64_t req_tid = -1;
        if (const auto* v64 = std::get_if<int64_t>(&it->second)) {
          req_tid = *v64;
        } else if (const auto* v32 = std::get_if<int32_t>(&it->second)) {
          req_tid = static_cast<int64_t>(*v32);
        }
        if (req_tid >= 0) {
          std::lock_guard<std::mutex> lock(state_mutex_);
          if (texture_id_ >= 0 && texture_id_ != req_tid) {
            result->Success(flutter::EncodableValue(true));
            return;
          }
        }
      }
    }
    TeardownSession(true);
    result->Success(flutter::EncodableValue(true));
  } else {
    result->NotImplemented();
  }
}

void StreamTexturePlugin::HandleCreateSession(
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  TeardownSession(false);

  if (!wsa_initialized_ || !texture_registrar_) {
    result->Error("UNAVAILABLE", "WinSock or TextureRegistrar unavailable");
    return;
  }

  const std::string token = GenerateHexToken(16);
  if (token.empty()) {
    result->Error("RNG_FAILED", "Failed to generate CSPRNG session token");
    return;
  }

  SOCKET listen_sock = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
  if (listen_sock == INVALID_SOCKET) {
    result->Error("SOCKET_FAILED", "Failed to create loopback TCP socket");
    return;
  }

  BOOL reuse = TRUE;
  setsockopt(listen_sock, SOL_SOCKET, SO_REUSEADDR,
             reinterpret_cast<const char*>(&reuse), sizeof(reuse));

  sockaddr_in addr{};
  addr.sin_family = AF_INET;
  addr.sin_port = htons(0);
  inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr);

  if (bind(listen_sock, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) ==
          SOCKET_ERROR ||
      listen(listen_sock, 4) == SOCKET_ERROR) {
    closesocket(listen_sock);
    result->Error("SOCKET_FAILED", "Failed to bind/listen on 127.0.0.1:0");
    return;
  }

  sockaddr_in bound{};
  int bound_len = sizeof(bound);
  if (getsockname(listen_sock, reinterpret_cast<sockaddr*>(&bound),
                  &bound_len) == SOCKET_ERROR) {
    closesocket(listen_sock);
    result->Error("SOCKET_FAILED", "getsockname failed");
    return;
  }
  const int bound_port = static_cast<int>(ntohs(bound.sin_port));

  texture_variant_ = std::make_unique<flutter::TextureVariant>(
      flutter::PixelBufferTexture(
          [this](size_t /*width*/,
                 size_t /*height*/) -> const FlutterDesktopPixelBuffer* {
            std::shared_ptr<FrameBuffer> frame;
            {
              std::lock_guard<std::mutex> lock(frame_mutex_);
              frame = front_frame_;
            }
            if (!frame || frame->rgba.empty() || frame->width == 0 ||
                frame->height == 0) {
              return nullptr;
            }
            struct PixelBufferHold {
              std::shared_ptr<FrameBuffer> frame;
              FlutterDesktopPixelBuffer descriptor{};
            };
            auto* hold = new PixelBufferHold();
            hold->frame = frame;
            hold->descriptor.buffer = hold->frame->rgba.data();
            hold->descriptor.width = hold->frame->width;
            hold->descriptor.height = hold->frame->height;
            hold->descriptor.release_context = hold;
            hold->descriptor.release_callback = [](void* ctx) {
              delete static_cast<PixelBufferHold*>(ctx);
            };
            return &hold->descriptor;
          }));

  const int64_t tid = texture_registrar_->RegisterTexture(texture_variant_.get());
  if (tid < 0) {
    texture_variant_.reset();
    closesocket(listen_sock);
    result->Error("TEXTURE_FAILED", "Failed to register FlutterTexture");
    return;
  }

  const uint64_t gen = session_generation_.fetch_add(1) + 1;
  {
    std::lock_guard<std::mutex> lock(state_mutex_);
    texture_id_ = tid;
    listen_socket_ = FromSocket(listen_sock);
    client_socket_ = kInvalidSocketVal;
  }

  worker_thread_ = std::thread(&StreamTexturePlugin::WorkerLoop, this, gen,
                               FromSocket(listen_sock), token);

  flutter::EncodableMap reply;
  reply[flutter::EncodableValue("textureId")] = flutter::EncodableValue(tid);
  reply[flutter::EncodableValue("port")] = flutter::EncodableValue(bound_port);
  reply[flutter::EncodableValue("token")] = flutter::EncodableValue(token);
  reply[flutter::EncodableValue("supported")] = flutter::EncodableValue(true);
  result->Success(flutter::EncodableValue(reply));
}

void StreamTexturePlugin::SetPointerLock(bool locked, bool emit_event) {
  if (locked) {
    if (pointer_locked_.load()) return;
    HWND hwnd = GetForegroundWindow();
    if (!hwnd) hwnd = GetActiveWindow();
    if (!hwnd) return;
    RECT rc{};
    if (!GetClientRect(hwnd, &rc)) return;
    POINT tl{rc.left, rc.top};
    POINT br{rc.right, rc.bottom};
    ClientToScreen(hwnd, &tl);
    ClientToScreen(hwnd, &br);
    RECT clip{tl.x, tl.y, br.x, br.y};
    if (clip.right <= clip.left || clip.bottom <= clip.top) return;

    const int cx = (clip.left + clip.right) / 2;
    const int cy = (clip.top + clip.bottom) / 2;
    locked_hwnd_val_ = reinterpret_cast<uintptr_t>(hwnd);
    ClipCursor(&clip);
    if (!cursor_hidden_.exchange(true)) {
      while (ShowCursor(FALSE) >= 0) {
      }
    }
    SetCursorPos(cx, cy);
    pointer_locked_.store(true);

    if (pointer_lock_thread_.joinable()) {
      pointer_lock_thread_.join();
    }
    pointer_lock_thread_ = std::thread([this, hwnd, cx, cy]() {
      while (pointer_locked_.load()) {
        if (GetForegroundWindow() != hwnd) {
          pointer_locked_.store(false);
          ClipCursor(nullptr);
          HWND dispatch_hwnd = nullptr;
          {
            std::lock_guard<std::mutex> lock(event_mutex_);
            dispatch_hwnd = static_cast<HWND>(dispatch_hwnd_);
          }
          if (dispatch_hwnd) {
            auto restore_cursor = +[](void* ctx) {
              auto* self = static_cast<StreamTexturePlugin*>(ctx);
              if (self->cursor_hidden_.exchange(false)) {
                while (ShowCursor(TRUE) < 0) {
                }
              }
            };
            PostMessageW(dispatch_hwnd, kDrainEventsMsg,
                         reinterpret_cast<WPARAM>(restore_cursor),
                         reinterpret_cast<LPARAM>(this));
          }
          flutter::EncodableMap ev;
          ev[flutter::EncodableValue("type")] =
              flutter::EncodableValue("pointer_lock");
          ev[flutter::EncodableValue("locked")] =
              flutter::EncodableValue(false);
          EmitEvent(ev);
          break;
        }
        POINT cur{};
        if (GetCursorPos(&cur)) {
          const int dx = cur.x - cx;
          const int dy = cur.y - cy;
          if (dx != 0 || dy != 0) {
            SetCursorPos(cx, cy);
            std::ostringstream oss;
            oss << "{\"op\":\"mouse_rel\",\"dx\":" << dx << ",\"dy\":" << dy
                << "}";
            SendControlJson(oss.str());
          }
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(4));
      }
    });
  } else {
    const bool was_locked = pointer_locked_.exchange(false);
    if (pointer_lock_thread_.joinable()) {
      if (std::this_thread::get_id() != pointer_lock_thread_.get_id()) {
        pointer_lock_thread_.join();
      }
    }
    locked_hwnd_val_ = 0;
    ClipCursor(nullptr);
    if (cursor_hidden_.exchange(false)) {
      while (ShowCursor(TRUE) < 0) {
      }
    }
    if (was_locked && emit_event) {
      flutter::EncodableMap ev;
      ev[flutter::EncodableValue("type")] =
          flutter::EncodableValue("pointer_lock");
      ev[flutter::EncodableValue("locked")] = flutter::EncodableValue(false);
      EmitEvent(ev);
    }
  }
}

void StreamTexturePlugin::TeardownSession(bool send_stop_packet) {
  SetPointerLock(false, false);
  if (send_stop_packet) {
    SendControlJson("{\"op\":\"stop\"}");
  }

  session_generation_.fetch_add(1);

  uintptr_t old_listen = kInvalidSocketVal;
  uintptr_t old_client = kInvalidSocketVal;
  int64_t old_tid = -1;
  {
    std::lock_guard<std::mutex> lock(state_mutex_);
    old_listen = listen_socket_;
    listen_socket_ = kInvalidSocketVal;
    old_client = client_socket_;
    client_socket_ = kInvalidSocketVal;
    old_tid = texture_id_;
    texture_id_ = -1;
  }

  if (old_client != kInvalidSocketVal) {
    // Unblock worker_thread_ via shutdown only; HandleClientSocket closes sock once before returning.
    shutdown(ToSocket(old_client), SD_BOTH);
  }
  if (old_listen != kInvalidSocketVal) {
    closesocket(ToSocket(old_listen));
  }

  if (worker_thread_.joinable()) {
    worker_thread_.join();
  }

  if (old_tid >= 0 && texture_registrar_) {
    texture_registrar_->UnregisterTexture(old_tid);
  }
  texture_variant_.reset();

  {
    std::lock_guard<std::mutex> lock(frame_mutex_);
    front_frame_.reset();
    back_frame_.reset();
  }
}

void StreamTexturePlugin::WorkerLoop(uint64_t generation,
                                     uintptr_t listen_socket,
                                     std::string expected_token) {
  SOCKET listen_sock = ToSocket(listen_socket);
  while (session_generation_.load() == generation) {
    sockaddr_in peer{};
    int peer_len = sizeof(peer);
    SOCKET client =
        accept(listen_sock, reinterpret_cast<sockaddr*>(&peer), &peer_len);
    if (client == INVALID_SOCKET) {
      break;
    }

    BOOL nodelay = TRUE;
    setsockopt(client, IPPROTO_TCP, TCP_NODELAY,
               reinterpret_cast<const char*>(&nodelay), sizeof(nodelay));

    const bool authenticated =
        HandleClient(generation, FromSocket(client), expected_token);
    if (authenticated) {
      break;
    }
  }
}

bool StreamTexturePlugin::HandleClient(uint64_t generation,
                                       uintptr_t client_socket,
                                       const std::string& expected_token) {
  SOCKET sock = ToSocket(client_socket);
  std::string auth_line;
  if (!RecvLine(sock, &auth_line, 256)) {
    closesocket(sock);
    return false;
  }

  const std::string expected_line = "AUTH " + expected_token;
  if (!ConstantTimeEquals(auth_line, expected_line)) {
    closesocket(sock);
    return false;
  }

  const char ok_resp[] = "OK\n";
  if (!SendAll(sock, reinterpret_cast<const uint8_t*>(ok_resp), 3)) {
    closesocket(sock);
    return false;
  }

  {
    std::lock_guard<std::mutex> lock(state_mutex_);
    if (session_generation_.load() != generation) {
      closesocket(sock);
      return true;
    }
    client_socket_ = client_socket;
  }

  {
    flutter::EncodableMap ev;
    ev[flutter::EncodableValue("type")] = flutter::EncodableValue("connected");
    EmitEvent(ev);
  }

  uint8_t header[9];
  std::vector<uint8_t> payload;
  std::string reason = "closed";

  while (session_generation_.load() == generation) {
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
      if (payload_len >= 12) {
        const uint32_t width = ReadU32LE(payload.data());
        const uint32_t height = ReadU32LE(payload.data() + 4);
        const uint32_t stride = ReadU32LE(payload.data() + 8);
        const uint64_t needed =
            12ull + static_cast<uint64_t>(height) * static_cast<uint64_t>(stride);
        if (width > 0 && width <= 16384 && height > 0 && height <= 16384 &&
            stride >= width * 4 && payload_len >= needed) {
          UpdateFrameFromBgra(width, height, stride, payload.data() + 12);
          int64_t tid = -1;
          {
            std::lock_guard<std::mutex> lock(state_mutex_);
            tid = texture_id_;
          }
          if (tid >= 0 && texture_registrar_ &&
              session_generation_.load() == generation) {
            texture_registrar_->MarkTextureFrameAvailable(tid);
          }
        }
      }
    } else if (kind == 2) {
      std::string json_str(reinterpret_cast<const char*>(payload.data()),
                           payload_len);
      flutter::EncodableMap ev;
      ev[flutter::EncodableValue("type")] = flutter::EncodableValue("telemetry");
      ev[flutter::EncodableValue("json")] = flutter::EncodableValue(json_str);
      EmitEvent(ev);
    }
  }

  bool should_emit_disconnect = false;
  {
    std::lock_guard<std::mutex> write_lock(write_mutex_);
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      if (client_socket_ == client_socket) {
        client_socket_ = kInvalidSocketVal;
        should_emit_disconnect = (session_generation_.load() == generation);
      }
    }
    closesocket(sock);
  }

  if (should_emit_disconnect) {
    flutter::EncodableMap ev;
    ev[flutter::EncodableValue("type")] =
        flutter::EncodableValue("disconnected");
    ev[flutter::EncodableValue("reason")] = flutter::EncodableValue(reason);
    EmitEvent(ev);
  }
  return true;
}

void StreamTexturePlugin::UpdateFrameFromBgra(uint32_t width, uint32_t height,
                                              uint32_t stride,
                                              const uint8_t* bgra_pixels) {
  std::shared_ptr<FrameBuffer> target;
  {
    std::lock_guard<std::mutex> lock(frame_mutex_);
    if (back_frame_ && back_frame_.use_count() == 1) {
      target = back_frame_;
    }
  }
  if (!target) {
    target = std::make_shared<FrameBuffer>();
  }

  const size_t pixel_bytes =
      static_cast<size_t>(width) * static_cast<size_t>(height) * 4u;
  target->width = width;
  target->height = height;
  target->rgba.resize(pixel_bytes);

  uint8_t* dst = target->rgba.data();
  for (uint32_t y = 0; y < height; ++y) {
    const uint8_t* src_row = bgra_pixels + static_cast<size_t>(y) * stride;
    uint8_t* dst_row = dst + static_cast<size_t>(y) * width * 4u;
    for (uint32_t x = 0; x < width; ++x) {
      const size_t i = static_cast<size_t>(x) * 4u;
      dst_row[i + 0] = src_row[i + 2];  // R
      dst_row[i + 1] = src_row[i + 1];  // G
      dst_row[i + 2] = src_row[i + 0];  // B
      dst_row[i + 3] = src_row[i + 3];  // A
    }
  }

  std::lock_guard<std::mutex> lock(frame_mutex_);
  back_frame_ = std::move(front_frame_);
  front_frame_ = std::move(target);
}

bool StreamTexturePlugin::SendControlJson(const std::string& json_payload) {
  std::lock_guard<std::mutex> write_lock(write_mutex_);
  uintptr_t sock_val = kInvalidSocketVal;
  {
    std::lock_guard<std::mutex> lock(state_mutex_);
    sock_val = client_socket_;
  }
  if (sock_val == kInvalidSocketVal) {
    return false;
  }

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

  return SendAll(ToSocket(sock_val), packet.data(), packet.size());
}

void StreamTexturePlugin::InitDispatchWindow() {
  WNDCLASSEXW wc{};
  wc.cbSize = sizeof(wc);
  wc.lpfnWndProc = DispatchWndProc;
  wc.hInstance = GetModuleHandleW(nullptr);
  wc.lpszClassName = kDispatchWindowClass;
  RegisterClassExW(&wc);
  HWND hwnd = CreateWindowExW(
      0, kDispatchWindowClass, L"", 0, 0, 0, 0, 0, HWND_MESSAGE, nullptr,
      wc.hInstance, nullptr);
  dispatch_hwnd_ = static_cast<void*>(hwnd);
}

void StreamTexturePlugin::DestroyDispatchWindow() {
  HWND hwnd = nullptr;
  {
    std::lock_guard<std::mutex> lock(event_mutex_);
    hwnd = static_cast<HWND>(dispatch_hwnd_);
    dispatch_hwnd_ = nullptr;
    pending_events_.clear();
  }
  if (hwnd) {
    DestroyWindow(hwnd);
  }
}

void StreamTexturePlugin::DrainPendingEventsOnUiThread() {
  std::deque<flutter::EncodableMap> local_queue;
  {
    std::lock_guard<std::mutex> lock(event_mutex_);
    local_queue.swap(pending_events_);
  }
  for (const auto& ev : local_queue) {
    std::lock_guard<std::mutex> lock(event_mutex_);
    if (!event_sink_) {
      break;
    }
    event_sink_->Success(flutter::EncodableValue(ev));
  }
}

void StreamTexturePlugin::EmitEvent(const flutter::EncodableMap& event) {
  if (GetCurrentThreadId() == ui_thread_id_) {
    std::lock_guard<std::mutex> lock(event_mutex_);
    if (event_sink_) {
      event_sink_->Success(flutter::EncodableValue(event));
    }
    return;
  }

  HWND hwnd = nullptr;
  bool should_post = false;
  {
    std::lock_guard<std::mutex> lock(event_mutex_);
    if (!event_sink_ || !dispatch_hwnd_) {
      return;
    }
    if (pending_events_.size() >= 64) {
      pending_events_.pop_front();
    }
    should_post = pending_events_.empty();
    pending_events_.push_back(event);
    hwnd = static_cast<HWND>(dispatch_hwnd_);
  }
  if (should_post && hwnd) {
    auto trampoline = +[](void* ctx) {
      static_cast<StreamTexturePlugin*>(ctx)->DrainPendingEventsOnUiThread();
    };
    PostMessageW(hwnd, kDrainEventsMsg, reinterpret_cast<WPARAM>(trampoline),
                 reinterpret_cast<LPARAM>(this));
  }
}

std::string StreamTexturePlugin::GenerateHexToken(size_t num_bytes) {
  std::vector<uint8_t> buf(num_bytes);
  const NTSTATUS status = BCryptGenRandom(
      nullptr, buf.data(), static_cast<ULONG>(buf.size()),
      BCRYPT_USE_SYSTEM_PREFERRED_RNG);
  if (status != 0) {
    return "";
  }
  static constexpr char kHex[] = "0123456789abcdef";
  std::string out;
  out.reserve(num_bytes * 2);
  for (uint8_t b : buf) {
    out.push_back(kHex[(b >> 4) & 0x0F]);
    out.push_back(kHex[b & 0x0F]);
  }
  return out;
}

bool StreamTexturePlugin::ConstantTimeEquals(const std::string& a,
                                             const std::string& b) {
  if (a.size() != b.size()) return false;
  uint8_t diff = 0;
  for (size_t i = 0; i < a.size(); ++i) {
    diff |= static_cast<uint8_t>(a[i]) ^ static_cast<uint8_t>(b[i]);
  }
  return diff == 0;
}

std::string StreamTexturePlugin::EncodeEncodableToJson(
    const flutter::EncodableValue& value) {
  std::ostringstream oss;
  SerializeEncodable(value, oss);
  return oss.str();
}
