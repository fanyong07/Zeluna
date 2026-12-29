# Only Windows native sources are overlaid. Flutter still registers and links
# the original package target with the locked libmpv and ANGLE libraries.
set(ZELUNA_VIDEO_DIR "${CMAKE_CURRENT_LIST_DIR}")
function(zeluna_video_sources plugin stage)
  file(STRINGS "${plugin}/../pubspec.yaml" version REGEX "^version:")
  set(original "")
  foreach(name IN ITEMS angle_surface_manager.h angle_surface_manager.cc thread_pool.h
                        media_kit_video_plugin.cc video_output.h video_output.cc
                        video_output_manager.h video_output_manager.cc)
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${plugin}/${name}")
    file(READ "${plugin}/${name}" input)
    string(REPLACE "\r\n" "\n" input "${input}")
    string(APPEND original "${input}")
  endforeach()
  string(SHA256 fingerprint "${original}")
  if(NOT version STREQUAL "version: 2.0.1" OR NOT fingerprint STREQUAL
     "62497c8e9ac9bca3559826c57cf4111b3396e6e16d40bc5b0e5d0c94d3bcd104")
    message(FATAL_ERROR "media_kit_video changed. Recheck Windows output ownership before upgrading.")
  endif()

  foreach(name IN ITEMS media_kit_video_plugin.h
                        media_kit_video_plugin_c_api.cc thread_pool.h utils.cc utils.h)
    configure_file("${plugin}/${name}" "${stage}/${name}" COPYONLY)
  endforeach()
  foreach(name IN ITEMS angle_surface_manager.h angle_surface_manager.cc angle_device.cc
                        video_output.h video_output.cc video_output_manager.h video_output_manager.cc)
    configure_file("${ZELUNA_VIDEO_DIR}/${name}" "${stage}/${name}" COPYONLY)
  endforeach()

  # Stop producers before the plugin's main-thread task queue is destroyed.
  file(READ "${plugin}/media_kit_video_plugin.cc" channel)
  string(REPLACE "\r\n" "\n" channel "${channel}")
  string(REPLACE "MediaKitVideoPlugin::~MediaKitVideoPlugin() {"
    "MediaKitVideoPlugin::~MediaKitVideoPlugin() {\n  video_output_manager_.reset();"
    channel "${channel}")
  # Dart can retire the mpv handle only after the render context has gone.
  string(REPLACE "video_output_manager_->Dispose(handle_value);\n    result->Success(flutter::EncodableValue(std::monostate{}));"
    [=[auto reply = std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>>(std::move(result));
    video_output_manager_->Dispose(handle_value, [this, reply]() {
      RunOnMainThread([reply]() {
        reply->Success(flutter::EncodableValue(std::monostate{}));
      });
    }, [this, reply]() {
      RunOnMainThread([reply]() {
        reply->Error("video_output_release_failed", "Cannot safely release the video output.");
      });
    });]=] channel "${channel}")
  if(NOT channel MATCHES "video_output_manager_\\.reset" OR
     NOT channel MATCHES "Dispose\\(handle_value, " OR
     NOT channel MATCHES "reply->Success" OR
     NOT channel MATCHES "video_output_release_failed")
    message(FATAL_ERROR "Windows media_kit channel lifecycle overlay did not apply")
  endif()
  file(WRITE "${stage}/media_kit_video_plugin.cc" "${channel}")
endfunction()

if(TARGET media_kit_video_plugin)
  get_target_property(plugin_dir media_kit_video_plugin SOURCE_DIR)
  set(output_dir "${CMAKE_CURRENT_BINARY_DIR}/zeluna_video")
  zeluna_video_sources("${plugin_dir}" "${output_dir}")
  target_include_directories(media_kit_video_plugin PRIVATE "${plugin_dir}")
  set_property(TARGET media_kit_video_plugin PROPERTY SOURCES
    "${output_dir}/angle_surface_manager.cc"
    "${output_dir}/angle_device.cc"
    "${output_dir}/media_kit_video_plugin_c_api.cc"
    "${output_dir}/media_kit_video_plugin.cc"
    "${output_dir}/video_output_manager.cc"
    "${output_dir}/video_output.cc"
    "${output_dir}/utils.cc")
endif()
