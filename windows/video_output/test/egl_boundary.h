#ifndef ZELUNA_EGL_BOUNDARY_H_
#define ZELUNA_EGL_BOUNDARY_H_
#include <Windows.h>

using EGLint = int;
using EGLDisplay = void*;
using EGLContext = void*;
using EGLSurface = void*;
using EGLConfig = void*;
enum {
  EGL_FALSE = 0, EGL_TRUE = 1, EGL_DRAW, EGL_READ, EGL_RED_SIZE, EGL_GREEN_SIZE, EGL_BLUE_SIZE,
  EGL_ALPHA_SIZE, EGL_DEPTH_SIZE, EGL_STENCIL_SIZE, EGL_NONE, EGL_WIDTH,
  EGL_HEIGHT, EGL_CONTEXT_CLIENT_VERSION, EGL_PLATFORM_ANGLE_TYPE_ANGLE,
  EGL_PLATFORM_ANGLE_TYPE_D3D11_ANGLE, EGL_PLATFORM_ANGLE_ENABLE_AUTOMATIC_TRIM_ANGLE,
  EGL_PLATFORM_ANGLE_MAX_VERSION_MAJOR_ANGLE, EGL_PLATFORM_ANGLE_MAX_VERSION_MINOR_ANGLE,
  EGL_PLATFORM_ANGLE_TYPE_D3D9_ANGLE, EGL_PLATFORM_ANGLE_DEVICE_TYPE_ANGLE,
  EGL_PLATFORM_ANGLE_DEVICE_TYPE_HARDWARE_ANGLE, EGL_D3D_TEXTURE_2D_SHARE_HANDLE_ANGLE,
  EGL_PLATFORM_ANGLE_ANGLE
};
#define EGL_NO_SURFACE nullptr
#define EGL_NO_DISPLAY nullptr
#define EGL_NO_CONTEXT nullptr
#define EGL_DEFAULT_DISPLAY nullptr
using PFNEGLGETPLATFORMDISPLAYEXTPROC = void* (*)(int, void*, const int*);
inline void* eglGetProcAddress(const char*) { return nullptr; }
inline int eglInitialize(void*, int*, int*) { return EGL_TRUE; }

namespace mock {
inline int surfaces = 0, contexts = 0, displays = 0, d3d = 0;
inline int fail_at = 0;
inline void* current = nullptr;
inline void* bound = nullptr;
inline void* reject_binding = nullptr;
inline int bind_failures = 0, detach_failures = 0, thread_releases = 0;
inline bool reject_surfaceless = false;
inline int release_failures = 0, destroy_failures = 0, destroyed_current = 0;
}
inline int eglMakeCurrent(void*, void* surface, void*, void* context) {
  if (surface && surface == mock::reject_binding) return EGL_FALSE;
  if (context && surface && mock::bind_failures > 0) {
    --mock::bind_failures;
    return EGL_FALSE;
  }
  if (context && !surface && mock::reject_surfaceless) return EGL_FALSE;
  if (!context && mock::detach_failures > 0) {
    --mock::detach_failures;
    return EGL_FALSE;
  }
  mock::current = surface;
  mock::bound = context;
  return EGL_TRUE;
}
inline void* eglGetCurrentContext() { return mock::bound; }
inline void* eglGetCurrentSurface(int) { return mock::current; }
inline int eglReleaseThread() {
  ++mock::thread_releases;
  if (mock::release_failures > 0) {
    --mock::release_failures;
    return EGL_FALSE;
  }
  mock::bound = mock::current = nullptr;
  return EGL_TRUE;
}
inline void glFinish() {}
inline int eglChooseConfig(void*, const int*, void**, int, int* count) {
  *count = 1;
  return EGL_TRUE;
}
inline void* eglCreateContext(void*, void*, void*, const int*) {
  ++mock::contexts;
  return new int(1);
}
inline void* eglCreatePbufferFromClientBuffer(
    void*, int, void*, void*, const int*) {
  if (mock::fail_at == 2) return nullptr;
  ++mock::surfaces;
  return new int(2);
}
inline int eglDestroySurface(void*, void* p) {
  if (mock::destroy_failures > 0) {
    --mock::destroy_failures;
    return EGL_FALSE;
  }
  if (mock::current == p) ++mock::destroyed_current;
  --mock::surfaces;
  delete static_cast<int*>(p);
  return EGL_TRUE;
}
inline void eglDestroyContext(void*, void* p) {
  --mock::contexts;
  delete static_cast<int*>(p);
}
inline void eglTerminate(void*) { --mock::displays; }
#endif
