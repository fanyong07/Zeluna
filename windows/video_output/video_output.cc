// Windows adaptation of media_kit_video 2.0.1 for Zeluna.
// Copyright (c) 2021 & onwards Hitesh Kumar Saini.
// Distributed under the MIT license. See LICENSE.

#include "video_output.h"

#include <algorithm>
#include <cstring>
#include <new>
#include <stdexcept>
#include <utility>

namespace {
// Bound each pair before D3D or the software pixel buffer sees it.
constexpr int kCpuWidth = 1920, kCpuHeight = 1080;
constexpr int kGpuWidth = 4096, kGpuHeight = 2160;
}  // namespace

// The mpv thread only signals the queue. The owner pointer is read and written
// exclusively by the queue, and a pending notification cannot keep it alive.
struct VideoOutput::Signal : std::enable_shared_from_this<Signal> {
  Signal(ThreadPool* thread, VideoOutput* output) : queue(thread), owner(output) {}
  static void Wake(void* cookie) noexcept {
    auto signal = static_cast<Signal*>(cookie)->weak_from_this().lock();
    if (!signal || signal->pending.exchange(true)) return;
    try {
      signal->queue->Post([signal] {
        signal->pending = false;
        if (signal->owner) signal->owner->Render();
      });
    } catch (...) {
      // No C++ exception may cross mpv's C callback. A later frame can retry.
      signal->pending = false;
    }
  }
  ThreadPool* queue;
  VideoOutput* owner;
  std::atomic<bool> pending{false};
};

// The locked Windows mpv software renderer faults on quarter-turn metadata and
// ignores half turns. Keep the source rotation, clear it only after decoding
// and rotate the resulting pixels before publishing them.
struct VideoOutput::Software {
  std::unique_ptr<mpv_handle, decltype(&mpv_destroy)> events{nullptr, mpv_destroy};
  std::unique_ptr<uint32_t[]> scratch;
  size_t capacity = 0;
  bool submitted = false, configured = false, deferred = false;
  int64_t source[3]{0, 0, -1};  // Display width and height before rotation, then degrees.
  std::pair<int64_t, int64_t> previous;
  bool automatic = true;

  bool Start(mpv_handle* handle, bool dynamic_size) {
    automatic = dynamic_size;
    events.reset(mpv_create_weak_client(handle, "zeluna_sw"));
    if (!events) return false;
    const char* properties[]{"video-params/dw", "video-params/dh", "video-params/rotate"};
    for (size_t i = 0; i < 3; ++i) {
      if (mpv_observe_property(events.get(), i, properties[i], MPV_FORMAT_INT64) < 0)
        return false;
    }
    const char* filter[]{"vf", "add", "@zeluna_sw:format=rotate=0", nullptr};
    submitted = mpv_command_async(events.get(), 3, filter) >= 0;
    return submitted;
  }

  void Close(mpv_handle* owner) {
    // The render context is already gone. Remove just our named filter if
    // the owner is reused with a different output. ID zero has no Dart waiter.
    events.reset();
    if (submitted) {
      const char* remove[]{"vf", "remove", "@zeluna_sw", nullptr};
      mpv_command_async(owner, 0, remove);
    }
  }

  bool Update(int64_t width, int64_t height) {
    // The Dart owner consumes events on the main client. This private channel
    // may be polled on the render thread only with zero timeout.
    while (true) {
      const auto* event = mpv_wait_event(events.get(), 0);
      if (event->event_id == MPV_EVENT_NONE) break;
      if (event->event_id == MPV_EVENT_END_FILE) {
        scratch.reset();
        capacity = 0;
      }
      if (event->event_id == MPV_EVENT_QUEUE_OVERFLOW)
        throw std::runtime_error("Lost software video parameters.");
      if (event->event_id == MPV_EVENT_COMMAND_REPLY && event->reply_userdata == 3) {
        if (event->error < 0) throw std::runtime_error("Cannot configure software video.");
        configured = true;
      }
      if (event->event_id == MPV_EVENT_PROPERTY_CHANGE && event->reply_userdata < 3) {
        const auto* p = static_cast<mpv_event_property*>(event->data);
        source[event->reply_userdata] = p && p->format == MPV_FORMAT_INT64 && p->data
            ? *static_cast<int64_t*>(p->data) : -1;
      }
    }
    if (!configured || source[0] <= 0 || source[1] <= 0 || source[2] < 0 ||
        width <= 0 || height <= 0) return false;
    const auto target = std::make_pair(width, height);
    auto current = std::make_pair(source[0], source[1]);
    if (source[2] == 90 || source[2] == 270) std::swap(current.first, current.second);
    // If the stream changed ahead of Dart, don't paint it into the last
    // episode's rectangle. An explicitly sized output may differ by design.
    if (automatic && target == previous && current != target) return false;
    previous = current;
    return true;
  }

  // Acknowledge a queued frame even if the display size or writable buffer
  // isn't available yet. mpv can redraw this same frame when it is ready.
  bool Defer(mpv_render_context* context) noexcept {
    deferred = true;
    int skip = 1;
    mpv_render_param params[] = {{MPV_RENDER_PARAM_SKIP_RENDERING, &skip},
                                 {MPV_RENDER_PARAM_INVALID, nullptr}};
    return mpv_render_context_render(context, params) >= 0;
  }

  bool Render(mpv_render_context* context, int width, int height, uint32_t* out) {
    const auto angle = source[2];
    const bool turn = angle == 90 || angle == 270;
    if (!turn && angle != 0 && angle != 180) return false;
    const auto count = static_cast<size_t>(width) * height;
    if (capacity != (turn ? count : 0)) {
      scratch.reset();
      capacity = 0;
      if (turn) {
        scratch.reset(new (std::nothrow) uint32_t[count]);
        if (!scratch) return false;
        capacity = count;
      }
    }
    int32_t size[]{turn ? height : width, turn ? width : height};
    size_t pitch = static_cast<size_t>(size[0]) * 4;
    mpv_render_param params[] = {{MPV_RENDER_PARAM_SW_SIZE, size},
                                 {MPV_RENDER_PARAM_SW_FORMAT, "rgb0"},
                                 {MPV_RENDER_PARAM_SW_STRIDE, &pitch},
                                 {MPV_RENDER_PARAM_SW_POINTER, turn ? scratch.get() : out},
                                 {MPV_RENDER_PARAM_INVALID, nullptr}};
    if (mpv_render_context_render(context, params) < 0) return false;
    if (angle == 180) std::reverse(out, out + count);
    if (turn) {
      // Transpose in short strips to avoid touching all destination rows at
      // once. Copy 32-bit pixels intact, without resampling or recolouring.
      for (int block = 0; block < height; block += 16) {
        const int end = (std::min)(height, block + 16);
        for (int x = 0; x < width; ++x) {
          for (int y = block; y < end; ++y) {
            const int dest = angle == 90 ? y * width + width - 1 - x
                                         : (height - 1 - y) * width + x;
            out[dest] = scratch[x * height + y];
          }
        }
      }
    }
    return true;
  }
};

// Flutter holds a raw TextureVariant until it invokes the unregister callback.
// Each registration owns its own immutable descriptors. Never consult the
// current output id, or the current output object, from a Flutter read callback.
struct VideoOutput::Texture {
  Texture(int w, int h, ANGLESurfaceManager* manager)
      : width(w), height(h), surface(manager) {
    if (surface) {
      backing = surface->RetainTexture();
      gpu.struct_size = sizeof(gpu);
      gpu.handle = surface->handle();
      gpu.width = gpu.visible_width = width;
      gpu.height = gpu.visible_height = height;
      gpu.format = kFlutterDesktopPixelFormatBGRA8888;
      gpu.release_callback = [](void*) {};
      variant = std::make_unique<flutter::TextureVariant>(flutter::GpuSurfaceTexture(
          kFlutterDesktopGpuSurfaceTypeDxgiSharedHandle, [this](auto, auto)
              -> const FlutterDesktopGpuSurfaceDescriptor* {
            std::lock_guard<std::mutex> guard(mutex);
            if (!active) return nullptr;
            if (surface) surface->Read();
            return &gpu;
          }));
    } else {
      pixels.reset(new (std::nothrow) uint32_t[static_cast<size_t>(width) * height]());
      if (!pixels) throw std::bad_alloc();
      cpu.buffer = reinterpret_cast<const uint8_t*>(pixels.get());
      cpu.width = width;
      cpu.height = height;
      cpu.release_context = this;
      cpu.release_callback = [](void* p) {
        auto* texture = static_cast<Texture*>(p);
        // Retire takes this same lock before the queue can disappear.
        std::lock_guard<std::mutex> guard(texture->mutex);
        texture->borrowed = false;
        if (!texture->active) return;
        if (auto wake = texture->redraw.lock()) Signal::Wake(wake.get());
        texture->redraw.reset();
      };
      variant = std::make_unique<flutter::TextureVariant>(
          flutter::PixelBufferTexture([this](auto, auto) -> const FlutterDesktopPixelBuffer* {
            std::lock_guard<std::mutex> guard(mutex);
            if (!active || borrowed) return nullptr;
            borrowed = true;
            return &cpu;
          }));
    }
  }

  int64_t id = 0;
  const int width, height;
  std::mutex mutex;
  bool active = true;
  ANGLESurfaceManager* surface;
  decltype(std::declval<ANGLESurfaceManager&>().RetainTexture()) backing;
  FlutterDesktopGpuSurfaceDescriptor gpu{};
  FlutterDesktopPixelBuffer cpu{};
  std::unique_ptr<uint32_t[]> pixels;
  bool borrowed = false;
  std::weak_ptr<Signal> redraw;
  std::unique_ptr<flutter::TextureVariant> variant;
};

VideoOutput::VideoOutput(int64_t handle, VideoOutputConfiguration configuration,
                         flutter::PluginRegistrarWindows* registrar,
                         ThreadPool* queue, Notify notify)
    : handle_(reinterpret_cast<mpv_handle*>(handle)),
      registrar_(registrar),
      notify_(std::move(notify)),
      signal_(std::make_shared<Signal>(queue, this)),
      width_(configuration.width), height_(configuration.height) {
  mpv_set_option_string(handle_, "video-sync", "audio");
  mpv_set_option_string(handle_, "video-timing-offset", "0");
  if ((!configuration.enable_hardware_acceleration || !StartGpu()) &&
      (context_ || !StartSoftware())) {
    FailOutput();
    return;
  }
  int width, height;
  Dimensions(width, height);
  if (!Resize(width, height)) {
    FailOutput();
    return;
  }
  // Dart needs the initial id even if the 1x1 bootstrap has no image.
  notify_(texture_->id, width ? texture_->width : 0, height ? texture_->height : 0);
  mpv_render_context_set_update_callback(context_, Signal::Wake, signal_.get());
  if (software_) mpv_set_wakeup_callback(software_->events.get(), Signal::Wake, signal_.get());
}

bool VideoOutput::StartSoftware() {
  software_ = std::make_unique<Software>();
  if (!software_->Start(handle_, width_.value_or(0) <= 0 || height_.value_or(0) <= 0))
    return false;
  mpv_render_param params[] = {
      {MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_SW},
      {MPV_RENDER_PARAM_INVALID, nullptr}};
  return mpv_render_context_create(&context_, handle_, params) == 0;
}

bool VideoOutput::StartGpu() {
  try {
    auto surface = std::make_unique<ANGLESurfaceManager>(1, 1);
    if (!surface->MakeCurrent(true)) return false;
    mpv_opengl_init_params gl{
        [](void*, const char* name) -> void* {
          // With the pinned libmpv + ANGLE, GPU timers retain memory per
          // frame. Decline only the optional timer entry point for this mpv.
          if (std::strcmp(name, "glQueryCounterEXT") == 0) return nullptr;
          return reinterpret_cast<void*>(eglGetProcAddress(name));
        },
        nullptr};
    mpv_render_param params[] = {
        {MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_OPENGL},
        {MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &gl},
        {MPV_RENDER_PARAM_INVALID, nullptr}};
    const auto status = mpv_render_context_create(&context_, handle_, params);
    const bool detached = surface->MakeCurrent(false);
    if (status != 0) return false;
    // Never create a second renderer if the first one still owns the core.
    surface_ = std::move(surface);
    return detached;
  } catch (...) {
    return false;
  }
}

VideoOutput::~VideoOutput() {
  Close();
}

bool VideoOutput::Close() {
  signal_->owner = nullptr;
  if (software_ && software_->events)
    mpv_set_wakeup_callback(software_->events.get(), nullptr, nullptr);
  failed_ = true;
  Retire();
  if (context_) {
    mpv_render_context_set_update_callback(context_, nullptr, nullptr);
    if (surface_ && !surface_->BindForCleanup()) return false;
    // A final queued frame can leave mpv waiting for this very worker for
    // 200 ms. Acknowledge it once, still freeing the context if that fails.
    if (software_ && (mpv_render_context_update(context_) & MPV_RENDER_UPDATE_FRAME))
      software_->Defer(context_);
    mpv_render_context_free(context_);
    context_ = nullptr;
  }
  if (software_) {
    software_->Close(handle_);
    software_.reset();
  }
  // Keep ownership on a permanent EGL failure. A later Close can retry
  // without freeing the mpv render context a second time.
  if (surface_ && !surface_->ReleaseSurfaces()) return false;
  surface_.reset();
  return true;
}

void VideoOutput::Retire() {
  auto old = std::move(texture_);
  if (!old) return;
  {
    // Drain an in-progress Read before SetSize destroys the old EGL surface.
    std::lock_guard<std::mutex> guard(old->mutex);
    old->active = false;
    old->surface = nullptr;
  }
  if (old->id <= 0) return;
  // A DXGI handle may still be in use by Flutter. Hold its backing texture
  // until unregister completes, without blocking the mpv or platform threads.
  registrar_->texture_registrar()->UnregisterTexture(old->id, [old] {});
}

void VideoOutput::FailOutput() {
  if (failed_) return;
  failed_ = true;
  if (context_) mpv_render_context_set_update_callback(context_, nullptr, nullptr);
  if (software_ && software_->events)
    mpv_set_wakeup_callback(software_->events.get(), nullptr, nullptr);
  notify_(0, 0, 0);
}

bool VideoOutput::ResizeGpu(int& width, int& height) {
  if (texture_) {
    // Drain Read before changing the shared texture. Its descriptor keeps
    // the old external handle alive until Flutter finishes unregistering it.
    std::lock_guard<std::mutex> guard(texture_->mutex);
    texture_->surface = nullptr;
  }
  const int old_width = surface_->width(), old_height = surface_->height();
  const auto old_handle = surface_->handle();
  // Freeing an active mpv render context disables video until the next load.
  // Keep this GL context. Allow one transient failure, then one smaller size.
  for (int attempt = 0; attempt < 3; ++attempt) {
    if (attempt == 2) {
      if (texture_ && old_width > 1 && old_height > 1 &&
          old_width * height == old_height * width) {
        width = old_width;
        height = old_height;
        return true;
      }
      width /= 2;
      height /= 2;
      if (width <= 1 || height <= 1) return false;
    }
    try {
      surface_->SetSize(width, height);
      return surface_->handle() && surface_->width() == width &&
             surface_->height() == height;
    } catch (...) {
      // SetSize commits only a complete pair. Do not reuse a damaged target.
      if (!old_handle || surface_->handle() != old_handle ||
          surface_->width() != old_width || surface_->height() != old_height)
        return false;
    }
  }
  return false;
}

bool VideoOutput::Resize(int width, int height) try {
  // Remember the requested size separately from the working framebuffer.
  // A reduced output is retried only when the requested dimensions change.
  requested_width_ = width;
  requested_height_ = height;
  int w = width > 0 ? width : 1;
  int h = height > 0 ? height : 1;
  if (surface_) {
    if (!ResizeGpu(w, h)) return false;
    if (texture_ && texture_->gpu.handle == surface_->handle() &&
        texture_->width == w && texture_->height == h) {
      std::lock_guard<std::mutex> guard(texture_->mutex);
      texture_->surface = surface_.get();
      return true;
    }
  } else if (static_cast<size_t>(w) * h > kCpuWidth * kCpuHeight) {
    return false;
  }
  auto next = std::make_shared<Texture>(w, h, surface_.get());
  next->id = registrar_->texture_registrar()->RegisterTexture(next->variant.get());
  if (next->id <= 0) return false;
  Retire();
  texture_ = std::move(next);
  return true;
} catch (...) {
  return false;
}

void VideoOutput::SetSize(std::optional<int64_t> width, std::optional<int64_t> height) {
  if (failed_ || (width_ == width && height_ == height)) return;
  width_ = width;
  height_ = height;
  // The size and update come from different queues. Redraw if mpv already
  // signalled a frame. A paused video might never signal another one.
  if (received_update_) Render();
}

void VideoOutput::Dimensions(int& width, int& height) const {
  // media_kit_video's Dart adapter already observes video-params and sends
  // rotated display sizes via SetSize. Never block this queue on mpv's core.
  const auto dw = width_.value_or(0), dh = height_.value_or(0);
  if (dw <= 0 || dh <= 0) {
    width = height = 0;
    return;
  }
  int max_width = surface_ ? kGpuWidth : kCpuWidth;
  int max_height = surface_ ? kGpuHeight : kCpuHeight;
  if (dw < dh) std::swap(max_width, max_height);
  const double w = static_cast<double>(dw), h = static_cast<double>(dh);
  const double scale = (std::min)({1.0, max_width / w, max_height / h});
  width = (std::clamp)(static_cast<int>(w * scale), 1, max_width);
  height = (std::clamp)(static_cast<int>(h * scale), 1, max_height);
}

void VideoOutput::Render() try {
  if (failed_ || !context_) return;
  received_update_ = true;
  int width, height;
  Dimensions(width, height);
  bool update = false;
  if (software_) {
    update = (mpv_render_context_update(context_) & MPV_RENDER_UPDATE_FRAME) != 0;
    if (!software_->Update(width_.value_or(0), height_.value_or(0))) {
      if (update && !software_->Defer(context_)) FailOutput();
      return;
    }
    if (!update && !software_->deferred &&
        requested_width_ == width && requested_height_ == height) return;
  }
  if (width <= 0 || height <= 0) return;
  const auto previous = texture_->id;
  if (requested_width_ != width || requested_height_ != height) {
    if (!Resize(width, height)) {
      FailOutput();
      return;
    }
  }
  width = texture_->width;
  height = texture_->height;
  bool rendered = false;
  if (surface_) {
    const bool submitted = surface_->Draw([&] {
      mpv_opengl_fbo fbo{0, width, height, 0};
      mpv_render_param params[] = {{MPV_RENDER_PARAM_OPENGL_FBO, &fbo},
                                   {MPV_RENDER_PARAM_INVALID, nullptr}};
      rendered = mpv_render_context_render(context_, params) >= 0;
    });
    rendered = submitted && rendered;
  } else {
    std::lock_guard<std::mutex> guard(texture_->mutex);
    if (texture_->borrowed) {
      if (update && !software_->Defer(context_)) {
        FailOutput();
        return;
      }
      texture_->redraw = signal_;
      return;
    }
    software_->deferred = false;
    rendered = software_->Render(context_, width, height, texture_->pixels.get());
  }
  if (!rendered || !registrar_->texture_registrar()->MarkTextureFrameAvailable(texture_->id)) {
    FailOutput();
    return;
  }
  if (texture_->id != previous) notify_(texture_->id, width, height);
} catch (...) {
  FailOutput();
}
