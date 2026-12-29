#include "video_output_manager.h"
#include <chrono>
#include <cstdlib>
#include <thread>
#include <psapi.h>
#pragma comment(lib, "psapi.lib")

namespace {
using namespace std::chrono_literals;
[[noreturn]] void Fail(const char* why) {
  std::cerr << "FAIL " << why << std::endl;
  std::_Exit(1);  // A broken destructor may never return.
}
template <typename F>
void Until(F ready, const char* why) {
  const auto end = std::chrono::steady_clock::now() + 2s;
  while (!ready()) {
    if (std::chrono::steady_clock::now() > end) Fail(why);
    std::this_thread::sleep_for(1ms);
  }
}

void MeasureFrameCost(mpv_handle& mpv, flutter::TextureRegistrar& textures) {
  Until([&] {
    std::lock_guard<std::mutex> guard(mpv.mutex);
    return mpv.callback != nullptr;
  }, "register update callback");
  const auto deadline = std::chrono::steady_clock::now() + 30s;
  for (int i = 1; i <= 26000; ++i) {
    // Exactly one in flight. Neither dropped nor coalesced notifications can
    // make the slope look smaller than the dispatch cost per presented frame.
    mpv.Pulse();
    while (textures.presented != i) {
      if (std::chrono::steady_clock::now() > deadline) Fail("frame count stalled");
      std::this_thread::yield();
    }
    if (i % 5000 != 1000) continue;
    PROCESS_MEMORY_COUNTERS_EX memory{};
    DWORD handles = 0;
    if (!GetProcessMemoryInfo(GetCurrentProcess(),
            reinterpret_cast<PROCESS_MEMORY_COUNTERS*>(&memory), sizeof(memory)) ||
        !GetProcessHandleCount(GetCurrentProcess(), &handles)) Fail("process counters");
    std::cout << "presented=" << i << " private_bytes=" << memory.PrivateUsage
              << " handles=" << handles << std::endl;
  }
}
#ifdef ZELUNA_LIFECYCLE_API
// Dart sends the display dimensions independently from mpv's frame updates.
// Paused decoding may never supply a second update.
void EventDimensions(const std::string& test) {
  ThreadPool queue(1);
  mpv_handle mpv;
  flutter::PluginRegistrarWindows registrar;
  registrar.textures.count_frames = true;
  int64_t width = -1, height = -1;
  std::unique_ptr<VideoOutput> output;
  queue.Post([&] {
    output = std::make_unique<VideoOutput>(reinterpret_cast<int64_t>(&mpv),
        VideoOutputConfiguration{}, &registrar, &queue,
        [&](int64_t id, int64_t w, int64_t h) {
          if (id <= 0) Fail("valid frame rejected");
          width = w;
          height = h;
        });
  }).get();
  const auto pulse = [&] { mpv.Pulse(); queue.Post([] {}).get(); };
  const auto size = [&](int w, int h) {
    queue.Post([&] { output->SetSize(w, h); }).get();
    queue.Post([] {}).get();
  };
  if (width || height) Fail("bootstrap advertised a picture");
  mpv.active = true;
  const bool early = test != "size_first";
  if (early) pulse(); else size(640, 360);
  if (mpv.video_frames || width || height) Fail("frame published before both inputs");
  if (early) size(640, 360); else pulse();
  if (width != 640 || height != 360 || mpv.video_frames != 1) Fail("missing first paused frame");
  size(640, 360);
  if (mpv.video_frames != 1) Fail("duplicate size repainted");
  size(360, 640);
  if (width != 360 || height != 640 || mpv.video_frames != 2) Fail("missing portrait redraw");
  size(0, 0);
  pulse();
  if (mpv.video_frames != 2) Fail("missing dimensions presented");
  size(1280, 720);
  if (width != 1280 || height != 720 || mpv.video_frames != 3) Fail("missing resumed picture");
  if (registrar.textures.presented != 3 || sync_dimension_reads) Fail("render queue regression");
  mpv.active = false;
  queue.Post([&] { output.reset(); }).get();
  if (!mpv.freed || mpv.contexts || ANGLESurfaceManager::live) Fail("output retirement");
}

void CheckRenderQueue() {
  mpv_handle a, b;
  flutter::PluginRegistrarWindows registrar;
  std::atomic<int> ready{0}, released{0};
  VideoOutputManager manager(&registrar);
  const auto first = reinterpret_cast<int64_t>(&a);
  const auto second = reinterpret_cast<int64_t>(&b);
  auto notify = [&](int64_t id, int64_t, int64_t) { if (id > 0) ++ready; };
  manager.Create(first, {}, notify);
  manager.Create(second, {640, 360, true}, notify);
  Until([&] { return ready == 2; }, "two initial outputs");
  a.Pulse();
  manager.Dispose(second, [&] { ++released; });
  manager.Dispose(first, [&] { ++released; });
  Until([&] { return released == 2; }, "shared queue blocked on missing dimensions");
  if (sync_dimension_reads) Fail("synchronous property read on render queue");
  if (!a.freed || !b.freed) Fail("acknowledged an active renderer");
}

void SoftwareRotation(bool rejected) {
  ThreadPool queue(1);
  mpv_handle mpv;
  mpv.dimensions[0] = 3;
  mpv.dimensions[1] = 2;
  mpv.hold_filter = true;
  mpv.refuse_filter = rejected;
  flutter::PluginRegistrarWindows registrar;
  auto& textures = registrar.textures;
  textures.count_frames = true;
  int failures = 0;
  int64_t current = 0;
  std::unique_ptr<VideoOutput> output;
  queue.Post([&] {
    output = std::make_unique<VideoOutput>(reinterpret_cast<int64_t>(&mpv),
        VideoOutputConfiguration{std::nullopt, std::nullopt, false}, &registrar, &queue,
        [&](int64_t id, int64_t, int64_t) { current = id; if (!id) ++failures; });
    output->SetSize(3, 2);
  }).get();
  const auto pulse = [&](int angle) {
    mpv.dimensions[2] = angle;
    if (mpv.observer) mpv.observer->next = 0;
    mpv.Pulse();
    queue.Post([] {}).get();
  };
  pulse(0);
  if (textures.presented || !mpv.skipped || !mpv.observer || !mpv.observer->callback)
    Fail("unsafe software draw before filter acknowledgement");
  mpv.hold_filter = false;
  mpv.observer->callback(mpv.observer->cookie);
  queue.Post([] {}).get();
  if (rejected) {
    if (textures.presented || failures != 1) Fail("failed software filter ignored");
  } else {
    const auto check = [&](std::vector<uint32_t> expected, int count) {
      if (failures || textures.presented != count || textures.sample != expected)
        Fail("software orientation or first frame");
    };
    check({1, 2, 3, 4, 5, 6}, 1);
    pulse(90);
    if (textures.presented != 1) Fail("presented with old dimensions");
    queue.Post([&] { output->SetSize(2, 3); }).get();
    check({4, 1, 5, 2, 6, 3}, 2);
    // Flutter is still reading the old pixels when the only paused update
    // arrives. Equal bounds mean there is no second SetSize to rescue it.
    const auto* borrowed = textures.Borrow(current);
    if (!borrowed) Fail("missing software pixels");
    pulse(270);
    check({4, 1, 5, 2, 6, 3}, 2);
    borrowed->release_callback(borrowed->release_context);
    queue.Post([] {}).get();
    queue.Post([] {}).get();
    check({3, 6, 2, 5, 1, 4}, 3);
    pulse(180);
    queue.Post([&] { output->SetSize(3, 2); }).get();
    check({6, 5, 4, 3, 2, 1}, 4);
    pulse(0);
    check({1, 2, 3, 4, 5, 6}, 5);
    textures.hold = true;
    borrowed = textures.Borrow(current);
    if (!borrowed) Fail("second borrow");
    pulse(180);
    // A last decoded frame can be queued while teardown wins the race to
    // the worker. Its update must be acknowledged before mpv frees the VO.
    const int skipped = mpv.skipped;
    mpv.frame = true;
    queue.Post([&] { output.reset(); }).get();
    if (mpv.skipped != skipped + 1) Fail("unacknowledged frame at close");
    borrowed->release_callback(borrowed->release_context);
    queue.Post([] {}).get();
    textures.Finish();
    check({1, 2, 3, 4, 5, 6}, 5);
  }
  queue.Post([&] { output.reset(); }).get();
  if (mpv.observer || mpv.filter || mpv.contexts || sync_dimension_reads)
    Fail("software observer or filter survived release");
}

// Run the production worker with a real queue barrier after each notification.
// No new load is permitted to hide a disabled video track.
void LiveResize(const std::string& test) {
  ThreadPool queue(1);
  mpv_handle mpv;
  flutter::PluginRegistrarWindows registrar;
  auto& textures = registrar.textures;
  textures.count_frames = true;
  int width = 0, height = 0, failures = 0;
  int64_t id = 0;
  std::unique_ptr<VideoOutput> output;
  const bool boot = test == "live_boot" || test == "live_smaller";
  if (test == "live_initial") {
    ANGLESurfaceManager::throw_at = 640;
    ANGLESurfaceManager::persistent = true;
  }
  queue.Post([&] {
    output = std::make_unique<VideoOutput>(reinterpret_cast<int64_t>(&mpv),
        VideoOutputConfiguration{boot ? 0 : 640, boot ? 0 : 360, test != "live_cpu_cap"},
        &registrar, &queue, [&](int64_t next, int64_t w, int64_t h) {
      id = next;
      width = static_cast<int>(w);
      height = static_cast<int>(h);
      if (id <= 0) ++failures;
    });
  }).get();
  const auto pulse = [&] { mpv.Pulse(); queue.Post([] {}).get(); };
  mpv.active = true;
  if (!boot) pulse();
  if (test == "live_initial" && (width != 320 || height != 180))
    Fail("announced a size other than the initial framebuffer");
  if (boot && (width || height)) Fail("bootstrap advertised a picture");
  const int before = mpv.video_frames;
  if (test == "live_post") {
    reject_next_post = true;
    try { mpv.Pulse(); } catch (...) { Fail("exception escaped mpv callback"); }
    if (reject_next_post) Fail("Post rejection was not injected");
    queue.Post([] {}).get();
    if (mpv.video_frames != before) Fail("rejected frame presented");
  }
  const bool cap = test == "live_gpu_cap" || test == "live_cpu_cap";
  const bool blocked = test == "live_boot" || test == "live_bad_rollback" ||
      test == "live_registration" || test == "live_alloc" || test == "live_draw" ||
      test == "live_mark";
  const bool other = test == "live_other_shape";
  if (other || test == "live_once" || test == "live_persistent" ||
      test == "live_bad_rollback" || test == "live_smaller") {
    ANGLESurfaceManager::throw_at = 1280;
    ANGLESurfaceManager::persistent = test != "live_once";
    ANGLESurfaceManager::invalidate = test == "live_bad_rollback";
  }
  ANGLESurfaceManager::reject_all = test == "live_boot" || test == "live_reuse";
  textures.no_id = test == "live_registration";
  textures.bad_alloc = test == "live_alloc";
  mpv.fail_draw = test == "live_draw";
  textures.fail_mark = test == "live_mark";
  queue.Post([&] { output->SetSize(cap ? 16384 : 1280, cap ? 9216 : (other ? 960 : 720)); }).get();
  const int after_resize = before + (boot || blocked ? 0 : 1);
  // A rejected Flutter notification happens after mpv finishes drawing.
  const int rendered = after_resize + (test == "live_mark" ? 1 : 0);
  if (mpv.video_frames != rendered || textures.presented != after_resize)
    Fail("incorrect redraw after size change");
  for (int i = 0; i < 12; ++i) pulse();
  std::cout << test << " disabled=" << mpv.video_disabled << " failures=" << failures
            << " frames=" << mpv.video_frames - before << " output=" << width << "x" << height
            << " allocations=" << ANGLESurfaceManager::attempts << std::endl;
  if (mpv.video_disabled) Fail("freeing a live render context disabled this episode");
  if (blocked) {
    if (failures != 1 || id != 0 || width || height) Fail("missing terminal output error");
    if (textures.presented != before) Fail("false frame after output failure");
  } else {
    if (failures || mpv.video_frames - after_resize != 12 || textures.presented != after_resize + 12)
      Fail("picture stopped");
    if (ANGLESurfaceManager::attempts > 6) Fail("retrying allocations every frame");
    if (other && (width != 640 || height != 480)) Fail("stretched prior image");
    if (!cap && !other && (width * 9 != height * 16 || width < 320)) Fail("wrong aspect");
    if (test == "live_once" && width != 1280) Fail("transient resize did not recover");
    if ((test == "live_reuse" || test == "live_persistent") && width != 640)
      Fail("lost last usable size");
    if (test == "live_gpu_cap" && width * height > 4096 * 2160) Fail("GPU cap");
    if (test == "live_cpu_cap" && width * height > 1920 * 1080) Fail("CPU cap");
    ANGLESurfaceManager::reject_all = false;
    queue.Post([&] { output->SetSize(960, 540); }).get();
    pulse();
    if (width != 960 || height != 540) Fail("changed dimensions not reconsidered");
  }
  mpv.active = false;
  queue.Post([&] { output.reset(); }).get();
  if (mpv.contexts || ANGLESurfaceManager::live || mpv.callback_at_free)
    Fail("live resize cleanup");
}
#endif
}  // namespace

int main(int argc, char** argv) {
  if (argc != 2) return 2;
  const std::string test = argv[1];
#ifdef ZELUNA_LIFECYCLE_API
  if (test.rfind("live_", 0) == 0) {
    LiveResize(test);
    return 0;
  }
  if (test == "render_queue") {
    CheckRenderQueue();
    return 0;
  }
  if (test == "software_rotation" || test == "software_filter_error") {
    SoftwareRotation(test == "software_filter_error");
    return 0;
  }
  if (test == "signal_first" || test == "size_first") {
    EventDimensions(test);
    return 0;
  }
#endif
  if (test == "egl_start") ANGLESurfaceManager::reject_bind = true;
  if (test == "first_resize") ANGLESurfaceManager::throw_at = 32;
  if (test == "later_resize") ANGLESurfaceManager::throw_at = 80;
  mpv_handle mpv;
  flutter::PluginRegistrarWindows registrar;
  auto& textures = registrar.textures;
  mpv.reject_first = test == "fallback";
  textures.count_frames = test == "fixed_frames";
  textures.no_id = test == "empty";
  textures.hold = test == "resize" || test == "defer" || test == "stress";
  const auto handle = reinterpret_cast<int64_t>(&mpv);
  std::atomic<int64_t> width{-1};
  VideoOutputManager manager(&registrar);
  manager.Create(handle, {32, 24, test != "stride"},
                 [&](int64_t, int64_t w, int64_t) { width = w; });
  Until([&] { return width >= 0; }, "initial notification");
  if (test == "gl_timer") {
    if (!mpv.gl.get) Fail("missing ANGLE resolver");
    if (mpv.gl.get(mpv.gl.ctx, "glQueryCounterEXT")) Fail("optional GPU timers enabled");
    for (const auto* name : {"glDrawArrays", "glGenQueriesEXT", "glQueryCounter",
                             "glDeleteQueriesEXT", "glFenceSync", "glGetString"}) {
      if (mpv.gl.get(mpv.gl.ctx, name) != eglGetProcAddress(name))
        Fail("unrelated GL function filtered");
    }
  }
  if (textures.count_frames) {
    MeasureFrameCost(mpv, textures);
    manager.Dispose(handle);
    Until([&] { return mpv.freed.load(); }, "frame control cleanup");
    return 0;
  }
  if (test == "resize") {
    if (textures.ReadWidth(1) != 32) Fail("initial texture");
    manager.SetSize(handle, 80, 48);
    Until([&] { mpv.Pulse(); return width == 80; }, "new texture");
    if (textures.ReadWidth(2) != 80) Fail("new dimensions");
    // Flutter can request the old id until unregister's completion arrives.
    const auto old = textures.ReadWidth(1);
    std::cout << "retired id=1 width=" << old << std::endl;
    if (old != 0) Fail("retired texture read the new generation");
  }
  if (test == "stress") {
    std::atomic<bool> running{true};
    std::thread decoder([&] {
      while (running) {
        mpv.Pulse();
        std::this_thread::yield();
      }
    });
    // Deliberately keep every unregister pending until AFTER mpv destruction.
    for (int i = 1; i <= 200; ++i) {
      const int target = (i % 2) ? 80 : 32;
      manager.SetSize(handle, target, 48);
      Until([&] { return width == target; }, "resize during update storm");
      if (textures.ReadWidth(i) != 0) Fail("late read used another texture");
      if (textures.ReadWidth(i + 1) != static_cast<size_t>(target))
        Fail("missing live texture");
      if (ANGLESurfaceManager::live != i + 1) Fail("DXGI handle died early");
    }
    running = false;
    decoder.join();
  }
  if (test == "later_resize") {
    manager.SetSize(handle, 80, 48);
    Until([&] { mpv.Pulse(); return width == 80; }, "failed resize fallback");
  }
  if ((test == "first_resize" || test == "later_resize") && mpv.freed)
    Fail("transient failure destroyed the context");
  if (test == "stride" || test == "fallback" || test == "egl_start") {
    if (test == "egl_start" && mpv.gl.get) Fail("attempted GL setup without binding");
    mpv.Pulse();
    Until([&] { return mpv.stride_size.load() > 0; }, "software frame");
    std::cout << "stride bytes=" << mpv.stride_size.load()
              << " expected=" << sizeof(size_t) << std::endl;
    if (mpv.stride_size != sizeof(size_t)) Fail("software stride ABI");
  }
#ifdef ZELUNA_LIFECYCLE_API
  std::atomic<bool> acknowledged{false};
  if (test == "egl_release") {
    std::atomic<bool> refused{false};
    ANGLESurfaceManager::reject_release = true;
    manager.Dispose(handle, [&] { acknowledged = true; }, [&] { refused = true; });
    Until([&] { return acknowledged || refused; }, "missing surface release response");
    if (!refused || acknowledged || !mpv.freed || mpv.contexts || !ANGLESurfaceManager::live)
      Fail("unconfirmed surface disposal lost its owner");
    ANGLESurfaceManager::reject_release = false;
  }
  if (test == "egl_dispose") {
    std::atomic<bool> refused{false};
    ANGLESurfaceManager::reject_bind = true;
    manager.Dispose(handle, [&] { acknowledged = true; }, [&] { refused = true; });
    Until([&] { return acknowledged || refused; }, "missing release failure response");
    if (!refused || acknowledged || mpv.freed || mpv.contexts != 1 || textures.ReadWidth(1))
      Fail("unsafe release confirmed or texture still active");
    {
      std::lock_guard<std::mutex> guard(mpv.mutex);
      if (mpv.callback) Fail("callback survived failed release");
    }
    // A later explicit disposal may clean up after the binding is restored.
    manager.SetSize(handle, 640, 360);
    mpv.Pulse();
    ANGLESurfaceManager::reject_bind = false;
  }
  manager.Dispose(handle, [&] {
    if (!mpv.freed) Fail("dispose acknowledged before release");
    acknowledged = true;
  });
  Until([&] { return acknowledged.load(); }, "dispose acknowledgement");
#else
  manager.Dispose(handle);
#endif
  Until([&] { return mpv.freed.load(); },
        "render context waiting on nonexistent or deferred unregister");
  if (mpv.contexts) Fail("leaked render context");
  if (mpv.callback_at_free) Fail("mpv callback still registered on free");
  if (textures.hold && textures.ReadWidth(1) != 0) Fail("late texture read");
  textures.Finish();
  if (ANGLESurfaceManager::live != 0) Fail("retained DXGI backing after unregister");
  std::cout << "PASS " << test << std::endl;
}
