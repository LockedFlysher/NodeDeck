#ifndef RUNNER_STREAM_TEXTURE_PLUGIN_H_
#define RUNNER_STREAM_TEXTURE_PLUGIN_H_

#include <flutter/encodable_value.h>
#include <flutter/event_channel.h>
#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/texture_registrar.h>

#include <atomic>
#include <cstdint>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

// Native Windows FlutterTexture bridge implementing the NodeDeck loopback
// binary texture pipe (`NDFR` framing + `AUTH <token>\n` handshake).
class StreamTexturePlugin : public flutter::Plugin {
 public:
  static void RegisterWithRegistrar(flutter::PluginRegistrarWindows* registrar);

  explicit StreamTexturePlugin(flutter::PluginRegistrarWindows* registrar);
  virtual ~StreamTexturePlugin();

  StreamTexturePlugin(const StreamTexturePlugin&) = delete;
  StreamTexturePlugin& operator=(const StreamTexturePlugin&) = delete;

 private:
  struct FrameBuffer {
    uint32_t width = 0;
    uint32_t height = 0;
    std::vector<uint8_t> rgba;
    FlutterDesktopPixelBuffer descriptor{};
  };

  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& method_call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  void HandleCreateSession(
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void TeardownSession(bool send_stop_packet);
  void SetPointerLock(bool locked, bool emit_event);

  void WorkerLoop(uint64_t generation, uintptr_t listen_socket,
                  std::string expected_token);
  bool HandleClient(uint64_t generation, uintptr_t client_socket,
                    const std::string& expected_token);
  bool SendControlJson(const std::string& json_payload);
  void EmitEvent(const flutter::EncodableMap& event);
  void DrainPendingEventsOnUiThread();
  void InitDispatchWindow();
  void DestroyDispatchWindow();
  void UpdateFrameFromBgra(uint32_t width, uint32_t height, uint32_t stride,
                           const uint8_t* bgra_pixels);

  static std::string GenerateHexToken(size_t num_bytes);
  static bool ConstantTimeEquals(const std::string& a, const std::string& b);
  static std::string EncodeEncodableToJson(const flutter::EncodableValue& value);

  flutter::PluginRegistrarWindows* registrar_;
  flutter::TextureRegistrar* texture_registrar_;

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> method_channel_;
  std::unique_ptr<flutter::EventChannel<flutter::EncodableValue>> event_channel_;

  std::mutex event_mutex_;
  std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> event_sink_;
  std::deque<flutter::EncodableMap> pending_events_;
  void* dispatch_hwnd_ = nullptr;
  unsigned long ui_thread_id_ = 0;

  std::mutex state_mutex_;
  std::mutex write_mutex_;
  std::mutex frame_mutex_;

  std::unique_ptr<flutter::TextureVariant> texture_variant_;
  int64_t texture_id_ = -1;
  std::shared_ptr<FrameBuffer> front_frame_;
  std::shared_ptr<FrameBuffer> back_frame_;

  std::atomic<uint64_t> session_generation_{0};
  std::atomic<bool> pointer_locked_{false};
  std::atomic<bool> cursor_hidden_{false};
  std::thread pointer_lock_thread_;
  uintptr_t locked_hwnd_val_ = 0;
  uintptr_t listen_socket_ = ~static_cast<uintptr_t>(0);
  uintptr_t client_socket_ = ~static_cast<uintptr_t>(0);
  std::thread worker_thread_;
  bool wsa_initialized_ = false;
};

#endif  // RUNNER_STREAM_TEXTURE_PLUGIN_H_
