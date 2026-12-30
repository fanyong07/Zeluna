#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/event_channel.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <cstdint>
#include <memory>
#include <vector>

#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  bool SetIntegratedTitleBar(bool enabled);
  bool SetMiniWindow(bool enabled);
  bool EnterFullscreen();
  bool ExitFullscreen();
  bool IsFullscreen();
  bool RestoreWindowState();
  void FinishPlayerResize(HWND window);
  void StopRouteNotifications();

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      storage_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      network_channel_;
  std::unique_ptr<flutter::EventChannel<flutter::EncodableValue>>
      network_events_;
  std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> network_sink_;
  HANDLE route_notifications_ = nullptr;
  int64_t route_generation_ = 0;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      window_channel_;

  bool integrated_title_bar_ = false;
  std::vector<int32_t> caption_areas_;
  bool mini_window_ = false;
  RECT mini_original_rect_{};
  WINDOWPLACEMENT mini_original_placement_{};

  bool fullscreen_state_saved_ = false;
  bool resizing_player_ = false;
  LONG_PTR fullscreen_original_style_ = 0;
  LONG_PTR fullscreen_original_ex_style_ = 0;
  RECT fullscreen_original_rect_{};
  WINDOWPLACEMENT fullscreen_original_placement_{};
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
