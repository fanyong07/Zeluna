// Windows adaptation of media_kit_video 2.0.1 for Zeluna.
// Copyright (c) 2021 & onwards Hitesh Kumar Saini.
// Distributed under the MIT license. See LICENSE.

#include "angle_surface_manager.h"

#include <stdexcept>
#include <utility>

int ANGLESurfaceManager::instance_count_ = 0;

ANGLESurfaceManager::ANGLESurfaceManager(int32_t width, int32_t height)
    : width_(width), height_(height) {
  ++instance_count_;
  try {
    Create();
  } catch (...) {
    // C++ does not run the enclosing destructor when construction throws.
    // COM resources and the mutex are members with their own destructors.
    CleanUp();
    throw;
  }
}

ANGLESurfaceManager::~ANGLESurfaceManager() {
  CleanUp();
}

void ANGLESurfaceManager::SetSize(int32_t width, int32_t height) {
  std::lock_guard<std::mutex> guard(mutex_);
  if (width == width_ && height == height_) return;
  // One retained candidate at most. Never allocate over a failed release.
  if (!ReleaseRejected())
    throw std::runtime_error("Previous ANGLE surface is still in use.");
  // ANGLE must still have a valid surface to bind when libmpv frees its
  // OpenGL context after a failed allocation. Commit only a complete pair.
  const auto old_width = std::exchange(width_, width);
  const auto old_height = std::exchange(height_, height);
  const auto old_surface = std::exchange(surface_, EGL_NO_SURFACE);
  const auto old_internal = std::exchange(internal_handle_, nullptr);
  const auto old_public = std::exchange(handle_, nullptr);
  auto old_render = std::move(internal_d3d_11_texture_2D_);
  auto old_display = std::move(d3d_11_texture_2D_);
  try {
    Create();
    // A new pbuffer can exist but still fail its first bind. Keep the
    // previous D3D pair until this surface can be used and detached.
    if (!MakeCurrent(true) || !MakeCurrent(false))
      throw std::runtime_error("Unable to bind or detach ANGLE surface.");
    if (!DestroyDetached(old_surface))
      throw std::runtime_error("Unable to retire previous ANGLE surface.");
  } catch (...) {
    rejected_ = std::exchange(surface_, old_surface);
    if (rejected_ != EGL_NO_SURFACE)
      rejected_texture_ = std::move(internal_d3d_11_texture_2D_);
    width_ = old_width;
    height_ = old_height;
    internal_handle_ = old_internal;
    handle_ = old_public;
    internal_d3d_11_texture_2D_ = std::move(old_render);
    d3d_11_texture_2D_ = std::move(old_display);
    if (!ReleaseRejected())
      throw std::runtime_error("Cannot retire rejected ANGLE surface.");
    throw;
  }
}

bool ANGLESurfaceManager::DestroyDetached(EGLSurface surface) {
  return surface == EGL_NO_SURFACE ||
         (eglGetCurrentSurface(EGL_DRAW) != surface &&
          eglGetCurrentSurface(EGL_READ) != surface &&
          eglDestroySurface(display_, surface) == EGL_TRUE);
}

bool ANGLESurfaceManager::ReleaseRejected() {
  if (rejected_ == EGL_NO_SURFACE) return true;
  // If switching back also fails, try detaching the candidate directly.
  if (eglGetCurrentContext() == context_ && !MakeCurrent(true) &&
      !MakeCurrent(false)) return false;
  for (int attempt = 0; attempt < 2; ++attempt) {
    if (eglGetCurrentContext() == context_ && !MakeCurrent(false)) continue;
    if (DestroyDetached(rejected_)) {
      rejected_ = EGL_NO_SURFACE;
      rejected_texture_ = nullptr;
      return true;
    }
  }
  return false;
}

bool ANGLESurfaceManager::Draw(std::function<void()> callback) {
  std::lock_guard<std::mutex> guard(mutex_);
  if (!MakeCurrent(true)) return false;
  callback();
  SwapBuffers();
  return MakeCurrent(false);
}

bool ANGLESurfaceManager::MakeCurrent(bool value) {
  const auto target = value ? context_ : EGL_NO_CONTEXT;
  const auto draw = value ? surface_ : EGL_NO_SURFACE;
  for (int attempt = 0; attempt < 2; ++attempt) {
    if (eglMakeCurrent(display_, draw, draw, target) == EGL_TRUE &&
        eglGetCurrentContext() == target) return true;
  }
  // This worker owns the binding. Never detach a different output.
  if (!value && eglGetCurrentContext() == context_)
    return eglReleaseThread() == EGL_TRUE && eglGetCurrentContext() == EGL_NO_CONTEXT;
  return false;
}

bool ANGLESurfaceManager::BindForCleanup() {
  if (MakeCurrent(true)) return true;
  // A lost drawing surface need not prevent releasing the same GL context.
  return eglMakeCurrent(display_, EGL_NO_SURFACE, EGL_NO_SURFACE, context_) == EGL_TRUE &&
         eglGetCurrentContext() == context_;
}

void ANGLESurfaceManager::SwapBuffers() {
  glFinish();
}

void ANGLESurfaceManager::Create() {
  if (!CreateD3DTexture() || !internal_handle_ || !handle_)
    throw std::runtime_error("Unable to create shared D3D textures.");
  if (!CreateEGLDisplay() || !CreateAndBindEGLSurface())
    throw std::runtime_error("Unable to create ANGLE surface.");
}

bool ANGLESurfaceManager::ReleaseSurfaces() {
  if (display_ == EGL_NO_DISPLAY) return true;
  // During normal retirement the caller can keep this owner (and both
  // backing textures) if EGL still refuses to detach or destroy the surface.
  for (int attempt = 0; attempt < 3; ++attempt) {
    if (!ReleaseRejected()) continue;
    if (context_ != EGL_NO_CONTEXT && eglGetCurrentContext() == context_ &&
        !MakeCurrent(false)) continue;
    if (DestroyDetached(surface_)) {
      surface_ = EGL_NO_SURFACE;
      return true;
    }
  }
  return false;
}

void ANGLESurfaceManager::CleanUp() {
  --instance_count_;
  if (display_ == EGL_NO_DISPLAY) return;
  ReleaseSurfaces();
  if (context_ != EGL_NO_CONTEXT &&
      (eglGetCurrentContext() != context_ || MakeCurrent(false))) {
    eglDestroyContext(display_, context_);
  }
  if (instance_count_ == 0) eglTerminate(display_);
}

bool ANGLESurfaceManager::CreateAndBindEGLSurface() {
  if (context_ == EGL_NO_CONTEXT) {
    int count = 0;
    if (!eglChooseConfig(display_, kEGLConfigurationAttributes, &config_, 1, &count)
        || count == 0) return false;
    context_ = eglCreateContext(display_, config_, EGL_NO_CONTEXT, kEGLContextAttributes);
    if (context_ == EGL_NO_CONTEXT) return false;
  }
  // mpv renders into framebuffer 0 of the shared D3D pbuffer. No shader
  // samples this pbuffer, so it needs no separate GL texture or image binding.
  EGLint attributes[] = {EGL_WIDTH, width_, EGL_HEIGHT, height_, EGL_NONE};
  surface_ = eglCreatePbufferFromClientBuffer(
      display_, EGL_D3D_TEXTURE_2D_SHARE_HANDLE_ANGLE, internal_handle_,
      config_, attributes);
  return surface_ != EGL_NO_SURFACE;
}
