#include "angle_surface_manager.h"

#include <iostream>
#include <stdexcept>

bool ANGLESurfaceManager::CreateD3DTexture() {
  if (!d3d_11_device_) {
    d3d_11_device_ = std::make_shared<Resource>();
    d3d_11_device_context_ = std::make_shared<Resource>();
  }
  internal_d3d_11_texture_2D_ = std::make_shared<Resource>();
  internal_handle_ = internal_d3d_11_texture_2D_.get();
  if (mock::fail_at == 1) return false;
  d3d_11_texture_2D_ = std::make_shared<Resource>();
  handle_ = d3d_11_texture_2D_.get();
  return true;
}

bool ANGLESurfaceManager::CreateEGLDisplay() {
  if (!display_) {
    // All live outputs share the same display until the last termination.
    display_ = &mock::displays;
    mock::displays = 1;
  }
  return true;
}

bool Empty() {
  return !mock::d3d && !mock::surfaces && !mock::contexts &&
         !mock::displays && !mock::current && !mock::bound;
}

bool CheckFinalRelease() {
  ANGLESurfaceManager sibling(640, 360);
  for (int refusal : {1, 2}) {
    for (int i = 0; i < 8; ++i) {
      ANGLESurfaceManager output(1280, 720);
      mock::destroy_failures = refusal;
    }
    std::cout << "retired=8 refusal=" << refusal << " surfaces=" << mock::surfaces
              << " contexts=" << mock::contexts << " d3d=" << mock::d3d << std::endl;
    if (mock::surfaces != 1 || mock::contexts != 1 || mock::destroyed_current ||
        mock::d3d != 4 || mock::destroy_failures) return false;
  }
  return sibling.Draw([] {});
}

bool CheckBinding(int fault) {
  ANGLESurfaceManager output(640, 360);
  const auto saved = output.handle();
  const int releases = mock::thread_releases;
  mock::bind_failures = fault == 1 ? 1 : (fault == 2 ? 2 : 0);
  mock::detach_failures = (fault == 4 || fault == 5) ? 2 : 0;
  mock::release_failures = fault == 5 ? 1 : 0;
  mock::destroy_failures = fault == 6 ? 1 : 0;
  bool rolled_back = false;
  try {
    output.SetSize(1280, 720);
  } catch (const std::runtime_error&) {
    rolled_back = true;
  }
  const bool recovered = !mock::bind_failures && !mock::bound &&
      !mock::destroy_failures && ((fault != 4 && fault != 5) ||
      mock::thread_releases > releases);
  mock::bind_failures = fault == 3 ? 1 : 0;
  mock::detach_failures = mock::release_failures = 0;
  int frames = 0;
  const bool rendered = output.Draw([&] { ++frames; });
  std::cout << "pbuffer=" << fault << " rollback=" << rolled_back
            << " width=" << output.width() << " rendered=" << rendered
            << " destroyed_current=" << mock::destroyed_current << std::endl;
  const bool keep = fault == 2 || fault == 5 || fault == 6;
  return recovered && rendered && frames == 1 && rolled_back == keep &&
         (saved == output.handle()) == keep && output.width() == (keep ? 640 : 1280) &&
         !mock::bound && !mock::destroyed_current && mock::surfaces == 1 &&
         mock::contexts == 1 && mock::d3d == 4;
}

bool CheckFailedRetirement(int fault) {
  ANGLESurfaceManager output(640, 360);
  const auto handle = output.handle();
  if (!output.MakeCurrent(true)) return false;
  const auto previous = mock::current;
  if (!output.MakeCurrent(false)) return false;
  const bool persistent = fault == 8 || fault == 11;
  mock::destroy_failures = fault == 7 ? 2 : (fault == 8 ? 1000 : 0);
  mock::detach_failures = fault == 9 ? 4 : (fault == 10 ? 2 : (fault == 11 ? 1000 : 0));
  mock::release_failures = fault == 9 ? 2 : (fault == 10 ? 1 : (fault == 11 ? 1000 : 0));
  if (fault == 10 || fault == 11) mock::reject_binding = previous;
  int failed = 0;
  const int requests = persistent ? 100 : 1;
  for (int i = 0; i < requests; ++i) {
    try {
      output.SetSize(i % 2 ? 1280 : 960, 720);
    } catch (const std::runtime_error&) {
      ++failed;
    }
  }
  std::cout << "retirement=" << fault << " failed=" << failed
            << " surfaces=" << mock::surfaces << " bound=" << !!mock::bound
            << " destroyed_current=" << mock::destroyed_current << std::endl;
  const bool safe = failed == requests && output.handle() == handle &&
      (fault == 11 || !mock::bound) && !mock::destroyed_current &&
      mock::surfaces <= (persistent ? 2 : 1);
  mock::detach_failures = mock::release_failures = mock::destroy_failures = 0;
  mock::reject_binding = nullptr;
  if (!output.Draw([] {})) return false;
  output.SetSize(1280, 720);
  return safe && output.width() == 1280 && mock::surfaces == 1 && mock::d3d == 4;
}

int main() {
  for (const int fault : {1, 2}) {
    mock::fail_at = fault;
    try {
      ANGLESurfaceManager output(32, 24);
      return 1;
    } catch (const std::runtime_error&) {}
    if (!Empty()) return 2;
  }
  mock::fail_at = 0;
  {
    ANGLESurfaceManager output(32, 24);
    mock::bind_failures = 1;
    if (!output.MakeCurrent(true) || mock::bind_failures) return 7;
    const auto expected = eglGetCurrentContext();
    mock::detach_failures = 2;
    if (!output.MakeCurrent(false) || mock::thread_releases != 1 || mock::bound) return 8;
    mock::bind_failures = 2;
    if (!output.BindForCleanup() || !expected || mock::bound != expected || mock::current)
      return 9;
    output.MakeCurrent(false);
    mock::bind_failures = 2;
    mock::reject_surfaceless = true;
    if (output.BindForCleanup() || mock::bound) return 10;
    mock::reject_surfaceless = false;
    for (int i = 0; i < 200; ++i) {
      const auto saved = output.handle();
      const auto width = output.width();
      const int next = width == 1280 ? 1920 : 1280;
      const int height = next == 1280 ? 720 : 1080;
      mock::fail_at = i % 2 + 1;
      try {
        output.SetSize(next, height);
        return 3;
      } catch (const std::runtime_error&) {}
      output.MakeCurrent(true);
      if (!mock::current || saved != output.handle() || width != output.width()) return 4;
      output.MakeCurrent(false);
      mock::fail_at = 0;
      output.SetSize(next, height);
      if (mock::surfaces != 1 || mock::contexts != 1 || mock::displays != 1 ||
          mock::d3d != 4 || next != output.width()) return 5;
    }
    std::cout << "200 swaps + 200 rollbacks: EGL surfaces=" << mock::surfaces
              << " contexts=" << mock::contexts << " D3D objects=" << mock::d3d
              << std::endl;
  }
  if (!Empty()) return 6;
  // New pbuffer binding: once, both attempts, first Draw, failed detach,
  // failed thread release and a refused retirement of the old surface.
  bool pass = true;
  for (int fault : {1, 2, 3, 4, 5, 6}) {
    if (!CheckBinding(fault) || !Empty()) pass = false;
  }
  for (int fault : {7, 8, 9, 10, 11}) {
    if (!CheckFailedRetirement(fault) || !Empty()) pass = false;
  }
  if (!pass) return 11;
  if (!CheckFinalRelease() || !Empty()) return 12;
  std::cout << "No surviving objects after failed constructors or disposal." << std::endl;
}
