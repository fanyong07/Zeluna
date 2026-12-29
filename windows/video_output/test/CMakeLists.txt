cmake_minimum_required(VERSION 3.14)
project(ZelunaVideoFixture LANGUAGES CXX)

# Compile the real plugin's output and queue against deterministic host edges.
# Nothing writes back through Flutter's link to the shared package cache.
option(UPSTREAM "Run negative controls on the original locked dependency" OFF)
get_filename_component(root "${CMAKE_CURRENT_SOURCE_DIR}/../../.." ABSOLUTE)
set(plugin "${root}/windows/flutter/ephemeral/.plugin_symlinks/media_kit_video/windows")
set(stage "${CMAKE_CURRENT_BINARY_DIR}/fixture")
if(UPSTREAM)
  foreach(name IN ITEMS video_output.cc video_output.h video_output_manager.cc
                        video_output_manager.h thread_pool.h)
    configure_file("${plugin}/${name}" "${stage}/${name}" COPYONLY)
  endforeach()
else()
  # Verify that the generated Flutter target actually gets the overlay. Its
  # real binary is excluded here because this test intentionally has no SDK.
  set(MEDIA_KIT_LIBS_AVAILABLE ON)
  function(apply_standard_settings name)
  endfunction()
  add_subdirectory("${plugin}" upstream EXCLUDE_FROM_ALL)
  include("../overlay.cmake")
  set(stage "${CMAKE_CURRENT_BINARY_DIR}/zeluna_video")
  get_target_property(sources media_kit_video_plugin SOURCES)
  if(NOT "${stage}/video_output.cc" IN_LIST sources)
    message(FATAL_ERROR "The real plugin did not receive the video overlay")
  endif()
endif()

# Replace only external APIs. The render queue, callbacks, resizing, row stride
# and destructor are the actual plugin implementations in both builds.
foreach(name IN ITEMS angle_surface_manager.h client.h render.h render_gl.h
                      flutter/method_channel.h flutter/plugin_registrar_windows.h
                      flutter/standard_method_codec.h)
  configure_file(boundaries.h "${stage}/${name}" COPYONLY)
endforeach()
add_executable(output_fixture output_test.cc "${stage}/video_output.cc"
               "${stage}/video_output_manager.cc")
target_include_directories(output_fixture PRIVATE "${stage}")
target_compile_features(output_fixture PRIVATE cxx_std_17)
target_compile_definitions(output_fixture PRIVATE NOMINMAX _DISABLE_CONSTEXPR_MUTEX_CONSTRUCTOR)
if(MSVC)
  target_compile_definitions(output_fixture PRIVATE _HAS_EXCEPTIONS=0)
  target_compile_options(output_fixture PRIVATE /W4 /WX /wd4100 /EHsc)
endif()
enable_testing()
set(scenarios resize stride empty defer)
if(NOT UPSTREAM)
  target_compile_definitions(output_fixture PRIVATE ZELUNA_LIFECYCLE_API)
  # Inject one Post rejection on the caller thread in this private fixture.
  file(READ "${stage}/thread_pool.h" pool)
  string(REPLACE "class ThreadPool {" "#include <utility>\ninline thread_local bool reject_next_post = false;\nclass ThreadPool {" pool "${pool}")
  string(REPLACE "if (stop_) {" "if (stop_ || std::exchange(reject_next_post, false)) {" pool "${pool}")
  if(NOT pool MATCHES "std::exchange\\(reject_next_post")
    message(FATAL_ERROR "ThreadPool::Post failure injection did not apply")
  endif()
  file(WRITE "${stage}/thread_pool.h" "${pool}")
  list(APPEND scenarios stress fallback first_resize later_resize gl_timer
       live_once live_persistent live_reuse live_smaller live_boot live_bad_rollback
       live_registration live_alloc live_draw live_gpu_cap live_cpu_cap
       live_mark live_initial live_other_shape live_post egl_start egl_dispose
       egl_release signal_first size_first render_queue software_rotation software_filter_error)
endif()
foreach(scenario IN LISTS scenarios)
  add_test(NAME "${scenario}" COMMAND output_fixture "${scenario}")
  set_tests_properties("${scenario}" PROPERTIES TIMEOUT 10)
endforeach()


if(NOT UPSTREAM)
  # Compile the actual ANGLE owner, injecting faults below the surface layer.
  # GL texture creation is deliberately absent from this render-target API.
  set(angle "${CMAKE_CURRENT_BINARY_DIR}/angle_lifetime")
  foreach(name IN ITEMS angle_surface_manager.h angle_surface_manager.cc)
    configure_file("../${name}" "${angle}/${name}" COPYONLY)
  endforeach()
  foreach(name IN ITEMS EGL/egl.h EGL/eglext.h EGL/eglplatform.h
                        GLES2/gl2.h GLES2/gl2ext.h utils.h)
    configure_file(egl_boundary.h "${angle}/${name}" COPYONLY)
  endforeach()
  foreach(name IN ITEMS d3d.h d3d11.h wrl.h)
    configure_file(d3d_boundary.h "${angle}/${name}" COPYONLY)
  endforeach()
  add_executable(angle_fixture angle_test.cc "${angle}/angle_surface_manager.cc")
  target_include_directories(angle_fixture PRIVATE "${angle}")
  target_compile_features(angle_fixture PRIVATE cxx_std_17)
  if(MSVC)
    # Type-check D3D11 and WRL against the actual Windows SDK, with no GPU
    # device or executable required. Only EGL headers are stand-ins here.
    set(sdk "${CMAKE_CURRENT_BINARY_DIR}/angle_sdk")
    foreach(name IN ITEMS EGL/egl.h EGL/eglext.h EGL/eglplatform.h GLES2/gl2.h GLES2/gl2ext.h)
      configure_file(egl_boundary.h "${sdk}/${name}" COPYONLY)
    endforeach()
    add_library(angle_sdk OBJECT ../angle_device.cc ../angle_surface_manager.cc)
    target_include_directories(angle_sdk PRIVATE "${sdk}" "${plugin}")
    target_compile_features(angle_sdk PRIVATE cxx_std_17)
    target_compile_options(angle_sdk PRIVATE /W4 /WX /wd4100 /EHsc)
    target_compile_definitions(angle_sdk PRIVATE _HAS_EXCEPTIONS=0 _DISABLE_CONSTEXPR_MUTEX_CONSTRUCTOR)
    target_compile_options(angle_fixture PRIVATE /W4 /WX /wd4100 /EHsc)
    target_compile_definitions(angle_fixture PRIVATE _HAS_EXCEPTIONS=0)
  endif()
  add_test(NAME angle_lifetime COMMAND angle_fixture)
endif()
