// Windows adaptation of media_kit_video 2.0.1 for Zeluna.
// Copyright (c) 2021 & onwards Hitesh Kumar Saini.
// Distributed under the MIT license. See LICENSE.

#include "video_output_manager.h"

VideoOutputManager::VideoOutputManager(flutter::PluginRegistrarWindows* registrar)
    : registrar_(registrar) {}

VideoOutputManager::~VideoOutputManager() {
  queue_.Post([this] { outputs_.clear(); }).wait();
}

void VideoOutputManager::Create(int64_t handle, VideoOutputConfiguration configuration,
                                VideoOutput::Notify notify) {
  queue_.Post([this, handle, configuration, notify = std::move(notify)] {
    if (outputs_.count(handle)) return;
    outputs_.emplace(handle, std::make_unique<VideoOutput>(
        handle, configuration, registrar_, &queue_, notify));
  });
}

void VideoOutputManager::SetSize(int64_t handle, std::optional<int64_t> width,
                                std::optional<int64_t> height) {
  queue_.Post([this, handle, width, height] {
    auto output = outputs_.find(handle);
    if (output != outputs_.end()) output->second->SetSize(width, height);
  });
}

void VideoOutputManager::Dispose(int64_t handle, std::function<void()> done,
                                 std::function<void()> failed) {
  queue_.Post([this, handle, done = std::move(done), failed = std::move(failed)] {
    auto output = outputs_.find(handle);
    if (output != outputs_.end() && !output->second->Close()) {
      // No new callback can use the output. Keep the remaining resources
      // until a later release is safe. Dart must retain the core.
      if (failed) failed();
      return;
    }
    outputs_.erase(handle);
    if (done) done();
  });
}
