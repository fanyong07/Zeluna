#ifndef ZELUNA_VIDEO_BOUNDARIES_H_
#define ZELUNA_VIDEO_BOUNDARIES_H_

#include <Windows.h>
#include <atomic>
#include <cassert>
#include <cstring>
#include <functional>
#include <iostream>
#include <memory>
#include <mutex>
#include <unordered_map>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

enum { MPV_RENDER_PARAM_INVALID, MPV_RENDER_PARAM_API_TYPE,
       MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, MPV_RENDER_PARAM_OPENGL_FBO,
       MPV_RENDER_PARAM_SW_SIZE, MPV_RENDER_PARAM_SW_FORMAT,
       MPV_RENDER_PARAM_SW_STRIDE, MPV_RENDER_PARAM_SW_POINTER,
       MPV_FORMAT_NODE, MPV_FORMAT_NODE_MAP, MPV_FORMAT_INT64,
       MPV_RENDER_PARAM_SKIP_RENDERING, MPV_EVENT_NONE, MPV_EVENT_COMMAND_REPLY,
       MPV_EVENT_PROPERTY_CHANGE, MPV_EVENT_QUEUE_OVERFLOW, MPV_EVENT_END_FILE };
constexpr uint64_t MPV_RENDER_UPDATE_FRAME = 1;
struct mpv_event_property { int format; int64_t* data; };
struct mpv_event { int event_id, error; uint64_t reply_userdata; void* data; };
#define MPV_RENDER_API_TYPE_OPENGL "opengl"
#define MPV_RENDER_API_TYPE_SW "sw"
struct mpv_opengl_init_params { void* (*get)(void*, const char*); void* ctx; };
struct mpv_opengl_fbo { int id, w, h, format; };
struct mpv_node;
struct mpv_node_list { int num; char** keys; mpv_node* values; };
struct mpv_node { int format; struct { mpv_node_list* list; int64_t int64; } u; };
inline void* eglGetProcAddress(const char* name) { return const_cast<char*>(name); }
inline std::atomic<int> sync_dimension_reads{0};
inline int mpv_get_property(void*, const char*, int, mpv_node* value) {
  ++sync_dimension_reads;
  *value = {};
  return -1;
}
inline void mpv_set_option_string(void*, const char*, const char*) {}
inline void mpv_free_node_contents(mpv_node*) {}

// Preserve the pointee width before mpv's C API erases it. This observes the
// actual pitch variable without reading outside a deliberately short object.
struct mpv_render_param {
  int type;
  size_t stride_size = 0;
  mpv_opengl_init_params* gl = nullptr;
  int32_t* size = nullptr;
  uint32_t* pixels = nullptr;
  mpv_render_param(int key, const void*) : type(key) {}
  template <typename T>
  mpv_render_param(int key, T* ptr) : type(key) {
    if constexpr (std::is_same_v<T, mpv_opengl_init_params>) gl = ptr;
    if constexpr (std::is_same_v<T, int32_t>) size = ptr;
    if constexpr (std::is_same_v<T, uint32_t>) pixels = ptr;
    if (key == MPV_RENDER_PARAM_SW_STRIDE) stride_size = sizeof(*ptr);
  }
};
struct mpv_handle {
  std::mutex mutex;
  void (*callback)(void*) = nullptr;
  void* cookie = nullptr;
  std::atomic<size_t> stride_size{0};
  bool reject_first = false;
  bool active = false, video_disabled = false, fail_draw = false;
  int video_frames = 0;
  mpv_opengl_init_params gl{};
  std::atomic<int> contexts{0};
  std::atomic<bool> freed{false};
  std::atomic<bool> callback_at_free{false};
  mpv_handle* parent = nullptr;
  mpv_handle* observer = nullptr;
  int64_t dimensions[3]{32, 24, 0};
  uint64_t next = 0;
  int skipped = 0;
  bool filter = false, refuse_filter = false, hold_filter = false;
  std::atomic<bool> frame{false};
  mpv_event event{};
  mpv_event_property change{};
  void Pulse() {
    std::lock_guard<std::mutex> guard(mutex);
    frame = true;
    if (callback) callback(cookie);
  }
};
using mpv_render_context = mpv_handle;
inline mpv_handle* mpv_create_weak_client(mpv_handle* ctx, const char*) {
  ctx->observer = new mpv_handle();
  ctx->observer->parent = ctx;
  return ctx->observer;
}
inline void mpv_destroy(mpv_handle* weak) {
  if (weak->callback || !weak->parent) std::abort();
  weak->parent->observer = nullptr;
  delete weak;
}
inline int mpv_observe_property(mpv_handle* weak, uint64_t id, const char* name, int format) {
  const char* expected[]{"video-params/dw", "video-params/dh", "video-params/rotate"};
  return weak->parent && id < 3 && !std::strcmp(name, expected[id]) &&
         format == MPV_FORMAT_INT64 ? 0 : -1;
}
inline int mpv_command_async(mpv_handle* ctx, uint64_t id, const char** args) {
  if (std::strcmp(args[0], "vf") || args[3]) return -1;
  if (ctx->parent && id == 3 && !std::strcmp(args[1], "add") &&
      !std::strcmp(args[2], "@zeluna_sw:format=rotate=0")) return 0;
  if (!ctx->parent && !std::strcmp(args[1], "remove") &&
      !std::strcmp(args[2], "@zeluna_sw")) {
    ctx->filter = false;
    return 0;
  }
  return -1;
}
inline mpv_event* mpv_wait_event(mpv_handle* weak, double timeout) {
  auto* host = weak->parent;
  if (!host || timeout != 0) std::abort();
  auto& event = weak->event;
  event = {MPV_EVENT_NONE, 0, 0, nullptr};
  if (weak->next < 3) {
    weak->change = {MPV_FORMAT_INT64, host->dimensions + weak->next};
    event = {MPV_EVENT_PROPERTY_CHANGE, 0, weak->next++, &weak->change};
  } else if (weak->next == 3 && !host->hold_filter && !host->filter) {
    host->filter = !host->refuse_filter;
    event = {MPV_EVENT_COMMAND_REPLY, host->filter ? 0 : -1, weak->next++, nullptr};
  }
  return &event;
}
inline void mpv_set_wakeup_callback(mpv_handle* weak, void (*fn)(void*), void* cookie) {
  if (!weak->parent) std::abort();
  weak->callback = fn;
  weak->cookie = cookie;
}
inline uint64_t mpv_render_context_update(mpv_handle* ctx) {
  return ctx->frame.exchange(false) ? MPV_RENDER_UPDATE_FRAME : 0;
}
inline int mpv_render_context_create(mpv_handle** out, mpv_handle* ctx,
                                     mpv_render_param* params) {
  if (std::exchange(ctx->reject_first, false)) return -1;
  for (; params->type != MPV_RENDER_PARAM_INVALID; ++params) {
    if (params->type == MPV_RENDER_PARAM_OPENGL_INIT_PARAMS && params->gl)
      ctx->gl = *params->gl;
  }
  ++ctx->contexts;
  *out = ctx;
  return 0;
}
inline void mpv_render_context_set_update_callback(
    mpv_handle* ctx, void (*fn)(void*), void* cookie) {
  std::lock_guard<std::mutex> guard(ctx->mutex);
  ctx->callback = fn;
  ctx->cookie = cookie;
}
inline void mpv_render_context_free(mpv_handle* ctx) {
  std::lock_guard<std::mutex> guard(ctx->mutex);
  ctx->callback_at_free = ctx->callback != nullptr;
  // libmpv render.h: freeing a context while its VO is active disables
  // the current video track. Creating another context does not restore it.
  if (ctx->active) ctx->video_disabled = true;
  --ctx->contexts;
  ctx->freed = true;
}
inline int mpv_render_context_render(mpv_handle* ctx, mpv_render_param* params) {
  if (params->type == MPV_RENDER_PARAM_SKIP_RENDERING) {
    ++ctx->skipped;
    return 0;
  }
  if (ctx->fail_draw) return -1;
  if (ctx->active && !ctx->video_disabled) ++ctx->video_frames;
  bool pattern = false;
  for (; params->type != MPV_RENDER_PARAM_INVALID; ++params) {
    if (params->type == MPV_RENDER_PARAM_SW_SIZE)
      pattern = params->size && params->size[0] == 3 && params->size[1] == 2;
    if (params->type == MPV_RENDER_PARAM_SW_POINTER && pattern && params->pixels)
      for (uint32_t i = 0; i < 6; ++i) params->pixels[i] = i + 1;
    if (params->type == MPV_RENDER_PARAM_SW_STRIDE)
      ctx->stride_size = params->stride_size;
  }
  return 0;
}

class ANGLESurfaceManager {
 public:
  ANGLESurfaceManager(int w, int h) { SetSize(w, h); }
  void SetSize(int w, int h) {
    if (w == width_ && h == height_) return;
    ++attempts;
    if (w == throw_at || reject_all) {
      if (!persistent) throw_at = -1;
      if (invalidate) texture_.reset();
      throw std::runtime_error("injected D3D allocation failure");
    }
    width_ = w;
    height_ = h;
    ++live;
    texture_.reset(new int(w), [](int* p) { delete p; --live; });
  }
  inline static std::atomic<int> live{0};
  inline static int throw_at = -1, attempts = 0;
  inline static bool persistent = false, invalidate = false, reject_all = false;
  inline static bool reject_bind = false;
  inline static bool reject_release = false;
  bool ReleaseSurfaces() { return !reject_release; }
  bool MakeCurrent(bool current) { return !current || !reject_bind; }
  bool BindForCleanup() { return !reject_bind; }
  bool Draw(const std::function<void()>& fn) { fn(); return true; }
  void Read() {}
  void* handle() const { return texture_.get(); }
  auto RetainTexture() const { return texture_; }
  int width() const { return width_; }
  int height() const { return height_; }
 private:
  std::shared_ptr<int> texture_;
  int width_ = 0, height_ = 0;
};

enum { kFlutterDesktopGpuSurfaceTypeDxgiSharedHandle, kFlutterDesktopPixelFormatBGRA8888 };
struct FlutterDesktopGpuSurfaceDescriptor {
  size_t struct_size, width, height, visible_width, visible_height;
  void* handle;
  int format;
  void (*release_callback)(void*);
  void* release_context;
};
struct FlutterDesktopPixelBuffer {
  const uint8_t* buffer;
  size_t width, height;
  void (*release_callback)(void*);
  void* release_context;
};

namespace flutter {
struct GpuSurfaceTexture {
  using Callback = std::function<const FlutterDesktopGpuSurfaceDescriptor*(size_t,size_t)>;
  GpuSurfaceTexture(int, Callback f) : read(std::move(f)) {}
  Callback read;
};
struct PixelBufferTexture {
  using Callback = std::function<const FlutterDesktopPixelBuffer*(size_t,size_t)>;
  explicit PixelBufferTexture(Callback f) : read(std::move(f)) {}
  Callback read;
};
using TextureVariant = std::variant<GpuSurfaceTexture, PixelBufferTexture>;
class TextureRegistrar {
 public:
  bool no_id = false, hold = false, bad_alloc = false;
  int64_t RegisterTexture(TextureVariant* t) {
    std::lock_guard<std::mutex> guard(mutex_);
    if (bad_alloc) throw std::bad_alloc();
    if (no_id) return 0;
    entries_[++id_] = t;
    return id_;
  }
  void UnregisterTexture(int64_t id, std::function<void()> done) {
    {
      std::lock_guard<std::mutex> guard(mutex_);
      if (hold) {
        pending_.emplace_back(std::move(done));
        return;
      }
      entries_.erase(id);
    }
    done();
  }
  bool count_frames = false;
  std::vector<uint32_t> sample;
  std::atomic<int> presented{0};
  bool fail_mark = false;
  bool MarkTextureFrameAvailable(int64_t id) {
    if (fail_mark) return false;
    if (count_frames && ReadWidth(id)) ++presented;
    return true;
  }
  const FlutterDesktopPixelBuffer* Borrow(int64_t id) {
    std::lock_guard<std::mutex> guard(mutex_);
    return std::get<PixelBufferTexture>(*entries_.at(id)).read(0, 0);
  }
  size_t ReadWidth(int64_t id) {
    std::lock_guard<std::mutex> guard(mutex_);
    auto found = entries_.find(id);
    if (found == entries_.end()) return 0;
    return std::visit([this](auto& texture) -> size_t {
      auto frame = texture.read(0, 0);
      if (!frame) return 0;
      auto width = frame->width;
      if constexpr (std::is_same_v<std::decay_t<decltype(texture)>, PixelBufferTexture>) {
        if (width * frame->height == 6) {
          sample.resize(6);
          std::memcpy(sample.data(), frame->buffer, 6 * sizeof(uint32_t));
        }
      }
      if (frame->release_callback) frame->release_callback(frame->release_context);
      return width;
    }, *found->second);
  }
  void Finish() {
    std::lock_guard<std::mutex> guard(mutex_);
    entries_.clear();
    for (auto& done : pending_) done();
    pending_.clear();
  }
 private:
  int64_t id_ = 0;
  std::mutex mutex_;
  std::unordered_map<int64_t, TextureVariant*> entries_;
  std::vector<std::function<void()>> pending_;
};
struct PluginRegistrarWindows {
  TextureRegistrar textures;
  TextureRegistrar* texture_registrar() { return &textures; }
};
}  // namespace flutter
#endif
