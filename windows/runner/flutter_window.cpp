#include <winsock2.h>
#include <ws2ipdef.h>
#include <iphlpapi.h>

#include "flutter_window.h"

#include <flutter/encodable_value.h>
#include <flutter/event_stream_handler_functions.h>
#include <flutter_windows.h>
#include <commctrl.h>
#include <dwmapi.h>
#include <netlistmgr.h>
#include <wrl/client.h>
#include <windowsx.h>

#include <cstdlib>
#include <optional>
#include <string>
#include <utility>

#include "flutter/generated_plugin_registrant.h"

#pragma comment(lib, "iphlpapi.lib")

namespace {

constexpr char kStorageChannelName[] = "app.anime.anime/storage";
constexpr char kWindowChannelName[] = "app.anime.anime/window";
constexpr char kNetworkChannelName[] = "app.anime.anime/network-status";
constexpr char kNetworkEventsName[] = "app.anime.anime/download-network-changes";
constexpr UINT kDefaultRouteChanged = WM_APP + 0x451;

// Recalculate the frame and change the outer bounds in one operation. Don't
// copy pixels from the previous player layout into the newly exposed area.
constexpr UINT kPlayerResizeFlags = SWP_NOOWNERZORDER | SWP_FRAMECHANGED |
                                    SWP_NOCOPYBITS | SWP_NOREDRAW |
                                    SWP_NOSENDCHANGING;

// Network callbacks run off the Flutter thread. Only post an invalidation,
// never the route, interface identity, destination or gateway.
void WINAPI DefaultRouteChanged(PVOID context, PMIB_IPFORWARD_ROW2 row,
                                MIB_NOTIFICATION_TYPE change) {
  if (!row || row->DestinationPrefix.PrefixLength == 0) {
    ::PostMessage(static_cast<HWND>(context), kDefaultRouteChanged,
                  change == MibInitialNotification ? 0 : 1, 0);
  }
}

// Flutter draws to a child HWND. Let Windows own the outside resize handles
// and a small strip just inside each edge, including the new top edge.
LRESULT FrameHitTest(HWND window, LPARAM position) {
  if (::IsZoomed(window) ||
      !(::GetWindowLongPtr(window, GWL_STYLE) & WS_THICKFRAME)) {
    return HTCLIENT;
  }
  POINT point{GET_X_LPARAM(position), GET_Y_LPARAM(position)};
  RECT client{};
  if (!::ScreenToClient(window, &point) || !::GetClientRect(window, &client)) {
    return HTCLIENT;
  }
  const int dpi = FlutterDesktopGetDpiForHWND(window);
  const int edge = ::MulDiv(2, dpi, 96);
  const int corner = ::MulDiv(10, dpi, 96);
  const bool left = point.x < edge;
  const bool right = point.x >= client.right - edge;
  if (point.y < ::MulDiv(5, dpi, 96) ||
      ((left || right) && point.y < corner)) {
    if (point.x < corner) return HTTOPLEFT;
    if (point.x >= client.right - corner) return HTTOPRIGHT;
    return HTTOP;
  }
  if (point.y >= client.bottom - edge ||
      ((left || right) && point.y >= client.bottom - corner)) {
    if (point.x < corner) return HTBOTTOMLEFT;
    if (point.x >= client.right - corner) return HTBOTTOMRIGHT;
    return HTBOTTOM;
  }
  if (left) return HTLEFT;
  if (right) return HTRIGHT;
  return HTCLIENT;
}

// Native non-client hits start the move on mouse-down, including a fast
// drag or a drag from maximized. Never hit a button using stale resize data.
LRESULT CaptionHitTest(HWND window, LPARAM position,
                       const std::vector<int32_t>& areas) {
  const auto edge = FrameHitTest(window, position);
  if (edge != HTCLIENT || areas.size() != 6 ||
      !(::GetWindowLongPtr(window, GWL_STYLE) & WS_CAPTION)) {
    return edge;
  }
  RECT client{};
  POINT point{GET_X_LPARAM(position), GET_Y_LPARAM(position)};
  if (!::GetClientRect(window, &client) ||
      std::abs(client.right - areas[0]) > 1 ||
      !::ScreenToClient(window, &point) ||
      point.y < 0 || point.y >= areas[1]) {
    return HTCLIENT;
  }
  return ((point.x >= areas[2] && point.x < areas[3]) ||
          (point.x >= areas[4] && point.x < areas[5]))
             ? HTCAPTION
             : HTCLIENT;
}

LRESULT CALLBACK FlutterFrameProc(HWND child, UINT message, WPARAM wparam,
                                  LPARAM lparam, UINT_PTR id, DWORD_PTR data) {
  const auto* areas = reinterpret_cast<const std::vector<int32_t>*>(data);
  if (message == WM_NCHITTEST &&
      CaptionHitTest(::GetParent(child), lparam, *areas) != HTCLIENT) {
    return HTTRANSPARENT;
  }
  if (message == WM_NCDESTROY) {
    ::RemoveWindowSubclass(child, FlutterFrameProc, id);
  }
  return ::DefSubclassProc(child, message, wparam, lparam);
}

bool RectEquals(const RECT& left, const RECT& right) {
  return left.left == right.left && left.top == right.top &&
         left.right == right.right && left.bottom == right.bottom;
}

bool SetWindowLongPtrChecked(HWND window, int index, LONG_PTR value) {
  ::SetLastError(ERROR_SUCCESS);
  const LONG_PTR previous = ::SetWindowLongPtr(window, index, value);
  return previous != 0 || ::GetLastError() == ERROR_SUCCESS;
}

// The compositor can present the resized host before Flutter's new swap chain
// is ready, centering or cropping the old sidebar for a frame. Hold just our
// own client area at its original bounds during the synchronous resize. Never
// read the desktop, take focus, persist pixels, or wait for a Dart callback.
class PlayerResizeFrame final {
 public:
  explicit PlayerResizeFrame(HWND host) : host_(host) {
    RECT area{};
    POINT position{};
    // Skip protected, hidden and oversized surfaces. The normal resize
    // remains available even when the transition cannot be composited.
    constexpr int64_t kMaxFramePixels = 4096LL * 2304;
    DWORD affinity = WDA_NONE;
    DWORD cloaked = 0;
    if (!::IsWindowVisible(host) || ::IsIconic(host) ||
        (::GetWindowLongPtr(host, GWL_EXSTYLE) & WS_EX_LAYERED) ||
        !::GetWindowDisplayAffinity(host, &affinity) || affinity != WDA_NONE ||
        FAILED(::DwmGetWindowAttribute(host, DWMWA_CLOAKED, &cloaked,
                                       sizeof(cloaked))) ||
        cloaked || !::GetClientRect(host, &area) ||
        !::ClientToScreen(host, &position) || area.right <= 0 ||
        area.bottom <= 0 ||
        static_cast<int64_t>(area.right) * area.bottom > kMaxFramePixels) {
      return;
    }

    HDC dc = ::CreateCompatibleDC(nullptr);
    if (!dc) return;
    BITMAPINFO info{};
    auto& header = info.bmiHeader;
    header.biSize = sizeof(header);
    header.biWidth = area.right;
    header.biHeight = -area.bottom;
    header.biPlanes = 1;
    header.biBitCount = 32;
    void* pixels = nullptr;
    HBITMAP image =
        ::CreateDIBSection(dc, &info, DIB_RGB_COLORS, &pixels, nullptr, 0);
    if (image) {
      auto previous = ::SelectObject(dc, image);
      if (previous && previous != HGDI_ERROR) {
        if (::PrintWindow(host, dc, PW_CLIENTONLY | PW_RENDERFULLCONTENT) &&
            ::GdiFlush() && HasContent(pixels, area.right * area.bottom)) {
          ShowFrame(dc, position, SIZE{area.right, area.bottom});
        }
        ::SelectObject(dc, previous);
      }
      ::DeleteObject(image);
    }
    ::DeleteDC(dc);
  }

  PlayerResizeFrame(const PlayerResizeFrame&) = delete;
  PlayerResizeFrame& operator=(const PlayerResizeFrame&) = delete;
  ~PlayerResizeFrame() { Reveal(); }

  // On entry the enlarged client extends beyond the held frame. Keep it
  // composited but transparent until the new video surface is presented.
  LONG_PTR PrepareExpansion(LONG_PTR style) {
    if (!frame_) return style;
    const auto current = ::GetWindowLongPtr(host_, GWL_EXSTYLE);
    if (!SetWindowLongPtrChecked(host_, GWL_EXSTYLE, current | WS_EX_LAYERED)) {
      return style;
    }
    // Keep a nonzero alpha so the compositor continues drawing this view.
    if (!::SetLayeredWindowAttributes(host_, 0, 1, LWA_ALPHA)) {
      SetWindowLongPtrChecked(host_, GWL_EXSTYLE, current);
      return style;
    }
    layered_ = true;
    return style | WS_EX_LAYERED;
  }

  void Reveal() {
    if (!frame_) return;
    ::DwmFlush();
    if (layered_) {
      ::SetLayeredWindowAttributes(host_, 0, 255, LWA_ALPHA);
      const auto style = ::GetWindowLongPtr(host_, GWL_EXSTYLE);
      SetWindowLongPtrChecked(host_, GWL_EXSTYLE,
                              style & ~static_cast<LONG_PTR>(WS_EX_LAYERED));
    }
    ::DestroyWindow(frame_);
    frame_ = nullptr;
  }

 private:
  static bool HasContent(const void* pixels, int count) {
    // Some video drivers return a uniform bitmap even on success.
    if (!pixels) return false;
    const auto* rgb = static_cast<const uint32_t*>(pixels);
    for (int i = 0; i < count; i += 997) {
      if ((rgb[i] ^ rgb[0]) & 0xffffff) return true;
    }
    return false;
  }

  void ShowFrame(HDC dc, POINT position, SIZE size) {
    HWND popup = ::CreateWindowExW(
        WS_EX_NOACTIVATE | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW | WS_EX_LAYERED,
        L"STATIC", L"", WS_POPUP, position.x, position.y, size.cx, size.cy,
        host_, nullptr, ::GetModuleHandle(nullptr), nullptr);
    if (!popup) return;
    const BOOL disable = TRUE;
    ::DwmSetWindowAttribute(popup, DWMWA_TRANSITIONS_FORCEDISABLED, &disable,
                            sizeof(disable));
    POINT origin{};
    if (!::UpdateLayeredWindow(popup, nullptr, &position, &size, dc, &origin,
                               0, nullptr, ULW_OPAQUE)) {
      ::DestroyWindow(popup);
      return;
    }
    ::ShowWindow(popup, SW_SHOWNOACTIVATE);
    frame_ = popup;
  }

  HWND host_;
  HWND frame_ = nullptr;
  bool layered_ = false;
};

std::wstring Utf16FromUtf8(const std::string& value) {
  if (value.empty()) {
    return std::wstring();
  }
  const int size = ::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                         value.data(),
                                         static_cast<int>(value.size()),
                                         nullptr, 0);
  if (size <= 0) {
    return std::wstring();
  }
  std::wstring result(size, L'\0');
  if (::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, value.data(),
                            static_cast<int>(value.size()), result.data(),
                            size) != size) {
    return std::wstring();
  }
  return result;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {
  // AppExitType::required can end the message loop without WM_CLOSE. Destroy
  // the host while the derived handler and the caption data are still alive.
  Destroy();
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  auto controller = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // A failed creation still tears down the host. Never forward its window
  // messages to a controller without a native view.
  if (!controller->engine() || !controller->view()) {
    return false;
  }
  flutter_controller_ = std::move(controller);
  RegisterPlugins(flutter_controller_->engine());
  network_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kNetworkChannelName,
          &flutter::StandardMethodCodec::GetInstance());
  network_channel_->SetMethodCallHandler(
      [this, costs = Microsoft::WRL::ComPtr<INetworkCostManager>()](
          const flutter::MethodCall<flutter::EncodableValue>& call,
          std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
              result) mutable {
        const bool playback = call.method_name() == "playbackNetwork";
        if (!playback && call.method_name() != "canPrefetchArtwork") {
          result->NotImplemented();
          return;
        }
        // A null destination reports the default connection. Only a plain
        // unrestricted result permits speculative traffic (no roaming flags).
        if (!costs) {
          ::CoCreateInstance(__uuidof(NetworkListManager), nullptr, CLSCTX_ALL,
                             IID_PPV_ARGS(costs.GetAddressOf()));
        }
        DWORD cost = NLM_CONNECTION_COST_UNKNOWN;
        const bool known = costs && SUCCEEDED(costs->GetCost(&cost, nullptr));
        if (!known) costs.Reset();
        if (playback) {
          std::string kind = "unknown";
          Microsoft::WRL::ComPtr<INetworkListManager> manager;
          VARIANT_BOOL connected = VARIANT_FALSE;
          if (known && SUCCEEDED(costs.As(&manager)) &&
              SUCCEEDED(manager->get_IsConnected(&connected))) {
            if (connected == VARIANT_FALSE) {
              kind = "offline";
            } else if (cost == NLM_CONNECTION_COST_UNRESTRICTED) {
              kind = "unmetered";
            } else if (cost != NLM_CONNECTION_COST_UNKNOWN) {
              kind = "metered";
            }
          }
          if (network_sink_ && !route_notifications_) kind = "unknown";
          result->Success(flutter::EncodableValue(flutter::EncodableList{
              flutter::EncodableValue(kind),
              flutter::EncodableValue(route_generation_),
              flutter::EncodableValue(kind != "unmetered")}));
          return;
        }
        result->Success(flutter::EncodableValue(
            known && cost == NLM_CONNECTION_COST_UNRESTRICTED));
      });
  using Value = flutter::EncodableValue;
  network_events_ = std::make_unique<flutter::EventChannel<Value>>(
      flutter_controller_->engine()->messenger(), kNetworkEventsName,
      &flutter::StandardMethodCodec::GetInstance());
  network_events_->SetStreamHandler(
      std::make_unique<flutter::StreamHandlerFunctions<Value>>(
          [this](const Value*, std::unique_ptr<flutter::EventSink<Value>>&& sink)
              -> std::unique_ptr<flutter::StreamHandlerError<Value>> {
            StopRouteNotifications();
            network_sink_ = std::move(sink);
            // Request an initial event to cover any change between the first
            // status read and the start of this subscription.
            if (::NotifyRouteChange2(AF_UNSPEC, DefaultRouteChanged, GetHandle(),
                                     TRUE, &route_notifications_) != NO_ERROR) {
              route_notifications_ = nullptr;
              network_sink_->Error("network_unavailable");
            }
            return nullptr;
          },
          [this](const Value*)
              -> std::unique_ptr<flutter::StreamHandlerError<Value>> {
            StopRouteNotifications();
            return nullptr;
          }));
  storage_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kStorageChannelName,
          &flutter::StandardMethodCodec::GetInstance());
  storage_channel_->SetMethodCallHandler(
      [](const flutter::MethodCall<flutter::EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
             result) {
        if (call.method_name() != "getAvailableBytes") {
          result->NotImplemented();
          return;
        }
        const auto* arguments =
            std::get_if<flutter::EncodableMap>(call.arguments());
        if (arguments == nullptr) {
          result->Error("storage_invalid_path", "A storage path is required.");
          return;
        }
        const auto path_it = arguments->find(flutter::EncodableValue("path"));
        if (path_it == arguments->end()) {
          result->Error("storage_invalid_path", "A storage path is required.");
          return;
        }
        const auto* path = std::get_if<std::string>(&path_it->second);
        const std::wstring wide_path =
            path == nullptr ? std::wstring() : Utf16FromUtf8(*path);
        if (wide_path.empty()) {
          result->Error("storage_invalid_path", "A storage path is required.");
          return;
        }
        ULARGE_INTEGER available_bytes{};
        if (!::GetDiskFreeSpaceExW(wide_path.c_str(), &available_bytes, nullptr,
                                   nullptr)) {
          result->Error("storage_query_failed",
                        "Available storage could not be read.");
          return;
        }
        result->Success(flutter::EncodableValue(
            static_cast<int64_t>(available_bytes.QuadPart)));
      });
  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kWindowChannelName,
          &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "setIntegratedTitleBar") {
          const auto* enabled = std::get_if<bool>(call.arguments());
          if (enabled == nullptr || !SetIntegratedTitleBar(*enabled)) {
            result->Error("window_caption_failed", "Could not change title bar.");
          } else {
            result->Success();
          }
          return;
        }
        if (call.method_name() == "setCaptionAreas") {
          const auto* areas = std::get_if<std::vector<int32_t>>(call.arguments());
          if (!areas || areas->size() != 6) {
            result->Error("invalid_caption_areas", "Invalid title bar bounds.");
          } else {
            caption_areas_ = *areas;
            result->Success();
          }
          return;
        }
        if (call.method_name() == "isMiniWindow") {
          result->Success(flutter::EncodableValue(mini_window_));
          return;
        }
        if (call.method_name() == "setMiniWindow") {
          const auto* enabled = std::get_if<bool>(call.arguments());
          if (!enabled || !SetMiniWindow(*enabled)) {
            result->Error("window_mini_failed", "Could not change mini window mode.");
          } else {
            result->Success(flutter::EncodableValue(mini_window_));
          }
          return;
        }
        if (call.method_name() == "isFullscreen") {
          result->Success(flutter::EncodableValue(IsFullscreen()));
          return;
        }
        if (call.method_name() == "setFullscreen") {
          const auto* enabled = std::get_if<bool>(call.arguments());
          if (enabled == nullptr) {
            result->Error("window_invalid_fullscreen",
                          "A fullscreen state is required.");
            return;
          }
          if (*enabled) {
            EnterFullscreen();
          } else {
            ExitFullscreen();
          }
          // Return the real native state, not an internal requested-state flag.
          result->Success(flutter::EncodableValue(IsFullscreen()));
          return;
        }
        result->NotImplemented();
      });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([this]() {
    if (GetHandle()) {
      Show();
    }
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::StopRouteNotifications() {
  if (route_notifications_) {
    ::CancelMibChangeNotify2(route_notifications_);
    route_notifications_ = nullptr;
  }
  network_sink_.reset();
}

void FlutterWindow::OnDestroy() {
  StopRouteNotifications();
  if (network_events_) {
    network_events_->SetStreamHandler(nullptr);
    network_events_.reset();
  }
  if (network_channel_) {
    network_channel_->SetMethodCallHandler(nullptr);
    network_channel_.reset();
  }
  if (window_channel_) {
    window_channel_->SetMethodCallHandler(nullptr);
    window_channel_.reset();
  }
  if (storage_channel_) {
    storage_channel_->SetMethodCallHandler(nullptr);
    storage_channel_.reset();
  }
  if (integrated_title_bar_ && flutter_controller_) {
    // The subclass borrows caption_areas_ until the child is destroyed.
    ::RemoveWindowSubclass(flutter_controller_->view()->GetNativeWindow(),
                           FlutterFrameProc, 1);
    integrated_title_bar_ = false;
  }
  flutter_controller_.reset();

  Win32Window::OnDestroy();
}

bool FlutterWindow::SetIntegratedTitleBar(bool enabled) {
  if (integrated_title_bar_ == enabled) return true;
  const HWND child = flutter_controller_->view()->GetNativeWindow();
  if (enabled && !::SetWindowSubclass(
                     child, FlutterFrameProc, 1,
                     reinterpret_cast<DWORD_PTR>(&caption_areas_))) {
    return false;
  }
  // Keep WS_OVERLAPPEDWINDOW, the outer bounds, z-order and placement intact.
  // Only the non-client calculation changes when entering/leaving browsing.
  integrated_title_bar_ = enabled;
  if (!::SetWindowPos(GetHandle(), nullptr, 0, 0, 0, 0,
                      SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE |
                          SWP_NOOWNERZORDER | SWP_FRAMECHANGED)) {
    integrated_title_bar_ = !enabled;
  }
  if (!integrated_title_bar_) {
    caption_areas_.clear();
    ::RemoveWindowSubclass(child, FlutterFrameProc, 1);
  }
  return integrated_title_bar_ == enabled;
}

bool FlutterWindow::SetMiniWindow(bool enabled) {
  if (enabled == mini_window_) return true;
  HWND window = GetHandle();
  if (enabled) {
    if ((fullscreen_state_saved_ || IsFullscreen()) && !ExitFullscreen())
      return false;
    const HMONITOR current =
        ::MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST);
    MONITORINFO monitor{sizeof(MONITORINFO)};
    mini_original_placement_.length = sizeof(WINDOWPLACEMENT);
    if (!::GetWindowPlacement(window, &mini_original_placement_) ||
        !::GetWindowRect(window, &mini_original_rect_) ||
        !::GetMonitorInfo(current, &monitor)) {
      return false;
    }
    if (::IsIconic(window) || ::IsZoomed(window))
      ::ShowWindow(window, SW_RESTORE);
    const int dpi = FlutterDesktopGetDpiForMonitor(current);
    const int width = ::MulDiv(560, dpi, 96);
    const int height = ::MulDiv(315, dpi, 96);
    const int margin = ::MulDiv(24, dpi, 96);
    // WM_GETMINMAXINFO runs synchronously while applying the mini bounds.
    mini_window_ = true;
    if (!::SetWindowPos(window, HWND_TOPMOST,
                        monitor.rcWork.right - width - margin,
                        monitor.rcWork.bottom - height - margin, width, height,
                        SWP_FRAMECHANGED | SWP_SHOWWINDOW)) {
      mini_window_ = false;
      ::SetWindowPlacement(window, &mini_original_placement_);
      return false;
    }
  } else {
    const RECT& rect = mini_original_rect_;
    if (!::SetWindowPos(window, HWND_NOTOPMOST, 0, 0, 0, 0,
                        SWP_NOMOVE | SWP_NOSIZE | SWP_FRAMECHANGED) ||
        !::SetWindowPlacement(window, &mini_original_placement_))
      return false;
    if (mini_original_placement_.showCmd == SW_SHOWNORMAL &&
        !::SetWindowPos(window, nullptr, rect.left, rect.top,
                        rect.right - rect.left, rect.bottom - rect.top,
                        SWP_NOZORDER | SWP_NOACTIVATE))
      return false;
  }
  mini_window_ = enabled;
  return true;
}

bool FlutterWindow::EnterFullscreen() {
  if (resizing_player_) return false;
  if (mini_window_ && !SetMiniWindow(false)) return false;
  HWND window = GetHandle();
  if (window == nullptr) {
    return false;
  }
  if (IsFullscreen()) {
    return true;
  }

  fullscreen_original_style_ = ::GetWindowLongPtr(window, GWL_STYLE);
  fullscreen_original_ex_style_ = ::GetWindowLongPtr(window, GWL_EXSTYLE);
  if (!::GetWindowRect(window, &fullscreen_original_rect_)) {
    return false;
  }
  fullscreen_original_placement_ = {};
  fullscreen_original_placement_.length = sizeof(WINDOWPLACEMENT);
  if (!::GetWindowPlacement(window, &fullscreen_original_placement_)) {
    return false;
  }

  HMONITOR monitor =
      ::MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST);
  MONITORINFO monitor_info{};
  monitor_info.cbSize = sizeof(MONITORINFO);
  if (monitor == nullptr || !::GetMonitorInfo(monitor, &monitor_info)) {
    return false;
  }

  fullscreen_state_saved_ = true;
  // Keep a maximized window maximized. Restoring it here shows the old
  // normal-size frame between the desktop and fullscreen frames.
  if (::IsIconic(window)) {
    ::ShowWindow(window, SW_RESTORE);
  }

  const RECT& monitor_rect = monitor_info.rcMonitor;
  resizing_player_ = true;
  PlayerResizeFrame frame(window);
  const LONG_PTR fullscreen_style =
      fullscreen_original_style_ &
      ~static_cast<LONG_PTR>(WS_OVERLAPPEDWINDOW);
  const LONG_PTR fullscreen_ex_style =
      fullscreen_original_ex_style_ &
      ~static_cast<LONG_PTR>(WS_EX_DLGMODALFRAME | WS_EX_WINDOWEDGE |
                             WS_EX_CLIENTEDGE | WS_EX_STATICEDGE);
  const auto resize_style = frame.PrepareExpansion(fullscreen_ex_style);
  const bool style_changed =
      SetWindowLongPtrChecked(window, GWL_STYLE, fullscreen_style);
  const bool ex_style_changed =
      SetWindowLongPtrChecked(window, GWL_EXSTYLE, resize_style);
  const bool positioned =
      ::SetWindowPos(window, HWND_TOP, monitor_rect.left, monitor_rect.top,
                     monitor_rect.right - monitor_rect.left,
                     monitor_rect.bottom - monitor_rect.top,
                     kPlayerResizeFlags) != FALSE;
  FinishPlayerResize(window);
  frame.Reveal();
  resizing_player_ = false;

  if (!style_changed || !ex_style_changed || !positioned || !IsFullscreen()) {
    RestoreWindowState();
    return false;
  }
  return true;
}

bool FlutterWindow::ExitFullscreen() {
  if (resizing_player_) return false;
  if (!fullscreen_state_saved_) {
    return !IsFullscreen();
  }
  return RestoreWindowState();
}

bool FlutterWindow::IsFullscreen() {
  HWND window = GetHandle();
  if (window == nullptr) {
    return false;
  }

  const LONG_PTR style = ::GetWindowLongPtr(window, GWL_STYLE);
  if ((style & static_cast<LONG_PTR>(WS_CAPTION | WS_THICKFRAME)) != 0) {
    return false;
  }

  RECT window_rect{};
  if (!::GetWindowRect(window, &window_rect)) {
    return false;
  }
  HMONITOR monitor =
      ::MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST);
  MONITORINFO monitor_info{};
  monitor_info.cbSize = sizeof(MONITORINFO);
  if (monitor == nullptr || !::GetMonitorInfo(monitor, &monitor_info)) {
    return false;
  }
  return RectEquals(window_rect, monitor_info.rcMonitor);
}

bool FlutterWindow::RestoreWindowState() {
  HWND window = GetHandle();
  if (window == nullptr || !fullscreen_state_saved_) {
    return false;
  }

  resizing_player_ = true;
  PlayerResizeFrame frame(window);
  const bool style_restored = SetWindowLongPtrChecked(
      window, GWL_STYLE, fullscreen_original_style_);
  const bool ex_style_restored = SetWindowLongPtrChecked(
      window, GWL_EXSTYLE, fullscreen_original_ex_style_);
  // Restore frame and bounds together. A separate SWP_FRAMECHANGED at the
  // monitor size exposes the native caption before our client layout returns.
  const RECT& rect = fullscreen_original_rect_;
  bool bounds_restored =
      ::SetWindowPos(window, nullptr, rect.left, rect.top,
                     rect.right - rect.left, rect.bottom - rect.top,
                     kPlayerResizeFlags | SWP_NOZORDER | SWP_NOACTIVATE) !=
      FALSE;
  const auto& placement = fullscreen_original_placement_;
  const bool maximized = placement.showCmd == SW_SHOWMAXIMIZED;
  if (!bounds_restored || (!maximized && placement.showCmd != SW_SHOWNORMAL) ||
      maximized != (::IsZoomed(window) != FALSE)) {
    bounds_restored = ::SetWindowPlacement(window, &placement) != FALSE;
  }
  FinishPlayerResize(window);
  frame.Reveal();
  resizing_player_ = false;

  const bool restored = style_restored && ex_style_restored &&
                        bounds_restored && !IsFullscreen();
  if (restored) {
    fullscreen_state_saved_ = false;
  }
  return restored;
}

void FlutterWindow::FinishPlayerResize(HWND window) {
  // Style changes can synchronously send several WM_SIZE messages. Resizing
  // the Flutter surface at each one presents an obsolete layout and forces
  // the renderer to recreate its surface more than once. Fit it only once
  // to the final client area, including on a failed transition.
  const auto view = flutter_controller_->view()->GetNativeWindow();
  RECT frame{};
  if (!::GetClientRect(window, &frame) ||
      !::SetWindowPos(view, nullptr, 0, 0, frame.right, frame.bottom,
                      SWP_NOACTIVATE | SWP_NOZORDER | SWP_NOREDRAW |
                          SWP_NOCOPYBITS)) {
    Win32Window::MessageHandler(window, WM_SIZE, SIZE_RESTORED, 0);
  }
  ::RedrawWindow(window, nullptr, nullptr, RDW_INVALIDATE | RDW_ALLCHILDREN);
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (resizing_player_ && (message == WM_SIZE || message == WM_NCPAINT)) {
    return 0;
  }
  if (message == kDefaultRouteChanged) {
    if (route_notifications_ && network_sink_) {
      if (wparam) ++route_generation_;
      network_sink_->Success();
    }
    return 0;
  }
  if (integrated_title_bar_) {
    if (message == WM_NCCALCSIZE && wparam != 0 &&
        (::GetWindowLongPtr(hwnd, GWL_STYLE) & WS_CAPTION)) {
      // Retain the system-calculated side and bottom insets at every DPI.
      // A maximized window extends past the work area by one frame thickness.
      auto& client = reinterpret_cast<NCCALCSIZE_PARAMS*>(lparam)->rgrc[0];
      const RECT outer = client;
      ::DefWindowProc(hwnd, message, wparam, lparam);
      client.top = outer.top + (::IsZoomed(hwnd) ? client.left - outer.left : 0);
      return 0;
    }
    if (message == WM_NCHITTEST) {
      return CaptionHitTest(hwnd, lparam, caption_areas_);
    }
    // window_manager consumes this message. Keep a draggable caption even
    // when resizing the 560 x 315 mini player.
    if (message == WM_GETMINMAXINFO && !fullscreen_state_saved_) {
      const int dpi = FlutterDesktopGetDpiForHWND(hwnd);
      auto& size = reinterpret_cast<MINMAXINFO*>(lparam)->ptMinTrackSize;
      size.x = ::MulDiv(430, dpi, 96);
      size.y = ::MulDiv(mini_window_ ? 240 : 340, dpi, 96);
      return 0;
    }
  }
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    // A delegate may consume a close request. Actual destruction still has
    // to detach the host and release its resources.
    if (result && message != WM_DESTROY) {
      return *result;
    }
  }

  switch (message) {
    case WM_NCACTIVATE:
      if (integrated_title_bar_) {
        return ::DefWindowProc(hwnd, message, wparam, -1);
      }
      break;
    case WM_FONTCHANGE:
      if (flutter_controller_) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
