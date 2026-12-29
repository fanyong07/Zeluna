// Windows adaptation of media_kit_video 2.0.1 for Zeluna.
// Copyright (c) 2021 & onwards Hitesh Kumar Saini.
// Distributed under the MIT license. See LICENSE.

#pragma once

#include <atomic>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <client.h>
#include <render.h>
#include <render_gl.h>
#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>
#include "angle_surface_manager.h"
#include "thread_pool.h"

struct VideoOutputConfiguration {
  std::optional<int64_t> width;
  std::optional<int64_t> height;
  bool enable_hardware_acceleration = true;
};

class VideoOutput {
 public:
  using Notify = std::function<void(int64_t, int64_t, int64_t)>;

  VideoOutput(int64_t handle, VideoOutputConfiguration configuration,
              flutter::PluginRegistrarWindows* registrar, ThreadPool* queue,
              Notify notify);
  ~VideoOutput();
  bool Close();
  void SetSize(std::optional<int64_t> width, std::optional<int64_t> height);

 private:
  struct Signal;
  struct Texture;
  struct Software;
  void Render();
  bool Resize(int width, int height);
  bool ResizeGpu(int& width, int& height);
  void FailOutput();
  bool StartSoftware();
  void Retire();
  void Dimensions(int& width, int& height) const;
  bool StartGpu();

  mpv_handle* handle_;
  flutter::PluginRegistrarWindows* registrar_;
  Notify notify_;
  std::shared_ptr<Signal> signal_;
  std::unique_ptr<Software> software_;
  std::unique_ptr<ANGLESurfaceManager> surface_;
  mpv_render_context* context_ = nullptr;
  std::shared_ptr<Texture> texture_;
  std::optional<int64_t> width_, height_;
  int requested_width_ = -1, requested_height_ = -1;
  bool received_update_ = false;
  bool failed_ = false;
};
