// Windows adaptation of media_kit_video 2.0.1 for Zeluna.
// Copyright (c) 2021 & onwards Hitesh Kumar Saini.
// Distributed under the MIT license. See LICENSE.

#pragma once

#include "video_output.h"

#include <unordered_map>

// All lifecycle commands and all rendering use one FIFO, including shutdown.
class VideoOutputManager {
 public:
  explicit VideoOutputManager(flutter::PluginRegistrarWindows* registrar);
  ~VideoOutputManager();
  void Create(int64_t handle, VideoOutputConfiguration configuration,
              VideoOutput::Notify notify);
  void SetSize(int64_t handle, std::optional<int64_t> width,
               std::optional<int64_t> height);
  void Dispose(int64_t handle, std::function<void()> done = {},
               std::function<void()> failed = {});

 private:
  flutter::PluginRegistrarWindows* registrar_;
  std::unordered_map<int64_t, std::unique_ptr<VideoOutput>> outputs_;
  ThreadPool queue_{1};
};
