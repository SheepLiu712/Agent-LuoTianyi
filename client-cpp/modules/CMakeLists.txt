set(profile_targets)
foreach(id IN LISTS enabled_modules)
  agentluo_module(mod_${id} mod_${id}/module.cpp)
  target_link_libraries(mod_${id} PUBLIC agentluo_contracts PRIVATE agentluo_support)
  list(APPEND profile_targets mod_${id})
  if(AGENTLUO_DYNAMIC_MODULES)
    install(TARGETS mod_${id} LIBRARY DESTINATION ${CMAKE_INSTALL_LIBDIR}/agentluo/modules
      COMPONENT ${AGENTLUO_COMPONENT_${id}})
  endif()
endforeach()
foreach(suffix pairing audio_replay local_ux diagnostics display_sdl2 input_touch device_health live2d debug_panel)
  string(TOUPPER "${suffix}" option_suffix)
  if(ENABLE_MOD_${option_suffix})
    set_target_properties(mod_${suffix} PROPERTIES CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN YES)
  endif()
endforeach()
if(ENABLE_MOD_CODEC_FFMPEG)
  target_link_libraries(mod_codec_ffmpeg PRIVATE PkgConfig::CODEC_FFMPEG)
  set_target_properties(mod_codec_ffmpeg PROPERTIES CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN YES)
endif()
if(ENABLE_MOD_DIAGNOSTICS)
  target_link_libraries(mod_diagnostics PRIVATE CURL::libcurl)
endif()
foreach(suffix preferences avatars data_transfer client_llm)
  string(TOUPPER "${suffix}" option_suffix)
  if(ENABLE_MOD_${option_suffix})
    target_link_libraries(mod_${suffix} PRIVATE CURL::libcurl)
    set_target_properties(mod_${suffix} PROPERTIES CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN YES)
  endif()
endforeach()
if(ENABLE_MOD_AUTH)
  target_link_libraries(mod_auth PRIVATE CURL::libcurl OpenSSL::Crypto OpenSSL::SSL)
endif()
foreach(backend sqlite memory)
  if(TARGET mod_sync_${backend})
    add_library(sync_${backend}_store STATIC mod_sync_${backend}/store.cpp
      mod_sync_${backend}/pending_store.cpp mod_sync_${backend}/media_cache.cpp)
    target_link_libraries(sync_${backend}_store PUBLIC agentluo_sync_core)
    target_link_libraries(mod_sync_${backend} PRIVATE sync_${backend}_store agentluo_sync_core)
    set_target_properties(sync_${backend}_store mod_sync_${backend} PROPERTIES
      CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN YES)
    if(AGENTLUO_DYNAMIC_MODULES AND CMAKE_CXX_COMPILER_ID STREQUAL "GNU")
      target_compile_options(sync_${backend}_store PRIVATE -fno-gnu-unique)
    endif()
  endif()
endforeach()
if(ENABLE_MOD_SYNC_SQLITE)
  target_sources(sync_sqlite_store PRIVATE mod_sync_sqlite/schema.cpp mod_sync_sqlite/maintenance.cpp)
  target_link_libraries(sync_sqlite_store PUBLIC ${AGENTLUO_SQLITE_TARGET})
endif()
if(ENABLE_MOD_DYNAMICS)
  target_link_libraries(mod_dynamics PRIVATE CURL::libcurl)
endif()
if(ENABLE_MOD_AUDIO)
  set(audio_sources mod_audio/audio_service.cpp mod_audio/playback_engine.cpp
    mod_audio/capture_controller.cpp mod_audio/recording_buffer.cpp mod_audio/alsa_backend.cpp
    mod_audio/virtual_backend.cpp mod_audio/backend_factory.cpp)
  target_sources(mod_audio PRIVATE ${audio_sources})
  list(TRANSFORM audio_sources PREPEND "${CMAKE_CURRENT_SOURCE_DIR}/")
  set(audio_sources "${audio_sources}" PARENT_SCOPE)
  target_link_libraries(mod_audio PRIVATE PkgConfig::AUDIO_ALSA)
endif()
if(ENABLE_MOD_AUDIO_REPLAY)
  set(replay_sources mod_audio_replay/replay_service.cpp mod_audio_replay/replay_session.cpp
    mod_audio_replay/media_loader.cpp mod_audio_replay/replay_renderer.cpp mod_audio_replay/replay_events.cpp)
  target_sources(mod_audio_replay PRIVATE ${replay_sources})
  list(TRANSFORM replay_sources PREPEND "${CMAKE_CURRENT_SOURCE_DIR}/")
  set(replay_sources "${replay_sources}" PARENT_SCOPE)
endif()
if(ENABLE_MOD_CHAT_WS)
  set(chat_ws_sources mod_chat_ws/chat_service.cpp mod_chat_ws/connection_supervisor.cpp
    mod_chat_ws/inbound_dispatcher.cpp mod_chat_ws/delivery_outbox.cpp mod_chat_ws/ack_tracker.cpp
    mod_chat_ws/reply_streams.cpp mod_chat_ws/voice_upload.cpp)
  target_sources(mod_chat_ws PRIVATE ${chat_ws_sources})
  list(TRANSFORM chat_ws_sources PREPEND "${CMAKE_CURRENT_SOURCE_DIR}/")
  set(chat_ws_sources "${chat_ws_sources}" PARENT_SCOPE)
  target_link_libraries(mod_chat_ws PRIVATE CURL::libcurl ixwebsocket OpenSSL::SSL OpenSSL::Crypto)
endif()
if(ENABLE_MOD_CALL)
  set(call_sources mod_call/call_service.cpp mod_call/call_session.cpp
    mod_call/call_transport.cpp mod_call/ordered_uplink.cpp mod_call/ordered_downlink.cpp
    mod_call/capture_ingress.cpp mod_call/playback_streams.cpp mod_call/capability_client.cpp)
  target_sources(mod_call PRIVATE ${call_sources})
  list(TRANSFORM call_sources PREPEND "${CMAKE_CURRENT_SOURCE_DIR}/")
  set(call_sources "${call_sources}" PARENT_SCOPE)
  target_link_libraries(mod_call PRIVATE ixwebsocket CURL::libcurl OpenSSL::SSL OpenSSL::Crypto)
endif()
if(ENABLE_MOD_DISPLAY_SDL2)
  find_package(PkgConfig REQUIRED)
  pkg_check_modules(DISPLAY_SDL QUIET IMPORTED_TARGET sdl2>=2.0.20)
  pkg_check_modules(DISPLAY_EGL QUIET IMPORTED_TARGET egl)
  pkg_check_modules(DISPLAY_GLES QUIET IMPORTED_TARGET glesv2)
  if(NOT DISPLAY_SDL_FOUND OR NOT DISPLAY_EGL_FOUND OR NOT DISPLAY_GLES_FOUND)
    message(FATAL_ERROR "Display SDL2 is enabled, but SDL2/EGL/GLES was not found. SDL2>=2.0.20 and target egl/glesv2 development packages are required.")
  endif()
  set(display_sources mod_display_sdl2/display_host.cpp mod_display_sdl2/input_translator.cpp
    mod_display_sdl2/idle_backlight_controller.cpp)
  target_sources(mod_display_sdl2 PRIVATE ${display_sources} mod_display_sdl2/sdl_backend.hpp)
  list(TRANSFORM display_sources PREPEND "${CMAKE_CURRENT_SOURCE_DIR}/")
  set(display_sources "${display_sources}" PARENT_SCOPE)
  target_link_libraries(mod_display_sdl2 PRIVATE PkgConfig::DISPLAY_SDL PkgConfig::DISPLAY_EGL PkgConfig::DISPLAY_GLES)
endif()
if(ENABLE_MOD_LIVE2D)
  find_package(PkgConfig REQUIRED)
  pkg_check_modules(LIVE2D_GLES QUIET IMPORTED_TARGET glesv2)
  if(NOT LIVE2D_GLES_FOUND)
    message(FATAL_ERROR "Live2D is enabled, but GLES was not found.")
  endif()
  target_sources(mod_live2d PRIVATE mod_live2d/live2d_service.cpp mod_live2d/cubism_renderer.cpp
    mod_live2d/motion_controller.cpp mod_live2d/hit_tester.cpp)
  target_link_libraries(mod_live2d PRIVATE PkgConfig::LIVE2D_GLES)
  if(AGENTLUO_DYNAMIC_MODULES AND CMAKE_CXX_COMPILER_ID STREQUAL "GNU")
    # GNU-unique template statics otherwise make a dlopen DSO permanently NODELETE.
    target_compile_options(mod_live2d PRIVATE -fno-gnu-unique)
  endif()
  set(cubism_core "")
  set(cubism_candidates)
  string(TOLOWER "${CMAKE_SYSTEM_PROCESSOR}" cubism_processor)
  if(cubism_processor MATCHES "^(aarch64|arm64)$")
    list(APPEND cubism_candidates "Core/dll/experimental/linux/arm64/libLive2DCubismCore.so"
      "Core/dll/linux/arm64/libLive2DCubismCore.so"
      "Core/lib/experimental/linux/arm64/libLive2DCubismCore.so"
      "Core/lib/experimental/linux/ARM64/libLive2DCubismCore.so")
  elseif(cubism_processor MATCHES "^(x86_64|amd64)$")
    list(APPEND cubism_candidates "Core/dll/linux/x86_64/libLive2DCubismCore.so"
      "Core/dll/experimental/linux/x86_64/libLive2DCubismCore.so"
      "Core/lib/linux/x86_64/libLive2DCubismCore.so"
      "Core/lib/experimental/linux/x86_64/libLive2DCubismCore.so")
  endif()
  foreach(candidate IN LISTS cubism_candidates)
    if(EXISTS "${AGENTLUO_CUBISM_SDK_DIR}/${candidate}")
      set(cubism_core "${AGENTLUO_CUBISM_SDK_DIR}/${candidate}")
      break()
    endif()
  endforeach()
  set(has_cubism OFF)
  if(CMAKE_SYSTEM_NAME STREQUAL "Linux" AND cubism_core
      AND EXISTS "${AGENTLUO_CUBISM_SDK_DIR}/Core/include/Live2DCubismCore.h")
    set(has_cubism ON)
    agentluo_validate_cubism_core("${cubism_core}")
    find_package(PNG REQUIRED)
    add_library(agentluo_cubism_core SHARED IMPORTED)
    set_target_properties(agentluo_cubism_core PROPERTIES IMPORTED_LOCATION "${cubism_core}" IMPORTED_NO_SONAME TRUE)
    target_include_directories(mod_live2d PRIVATE "${AGENTLUO_CUBISM_SDK_DIR}/Core/include")
    target_link_libraries(mod_live2d PRIVATE agentluo_cubism_core PNG::PNG)
    # Copy beside the module so its existing $ORIGIN RPATH works after deployment.
    add_custom_command(TARGET mod_live2d POST_BUILD COMMAND "${CMAKE_COMMAND}" -E copy_if_different
      "${cubism_core}" "$<TARGET_FILE_DIR:mod_live2d>/libLive2DCubismCore.so")
  endif()
  if(AGENTLUO_REQUIRE_CUBISM AND NOT has_cubism)
    message(FATAL_ERROR "Live2D requires Cubism Core and headers for ${CMAKE_SYSTEM_PROCESSOR} in ${AGENTLUO_CUBISM_SDK_DIR}")
  endif()
  target_compile_definitions(mod_live2d PRIVATE AGENTLUO_HAS_CUBISM=$<BOOL:${has_cubism}>)
  if(has_cubism)
    message(STATUS "mod_live2d Cubism Core (${CMAKE_SYSTEM_PROCESSOR}): ${cubism_core}")
  else()
    message(STATUS "mod_live2d: Cubism Core/header unavailable for ${CMAKE_SYSTEM_NAME}/${CMAKE_SYSTEM_PROCESSOR} in ${AGENTLUO_CUBISM_SDK_DIR}; AGENTLUO_HAS_CUBISM=0, explicit Stub degradation enabled")
  endif()
endif()
if(ENABLE_MOD_DEBUG_PANEL AND AGENTLUO_DYNAMIC_MODULES AND CMAKE_CXX_COMPILER_ID STREQUAL "GNU")
  target_compile_options(mod_debug_panel PRIVATE -fno-gnu-unique)
endif()
if(ENABLE_MOD_UI_SHELL)
  # No ImGui target, source, include or dependency lookup exists in OFF builds.
  find_package(PkgConfig REQUIRED)
  pkg_check_modules(UI_SHELL_SDL QUIET IMPORTED_TARGET sdl2>=2.0.20)
  pkg_check_modules(UI_SHELL_GLES QUIET IMPORTED_TARGET glesv2)
  if(NOT UI_SHELL_SDL_FOUND OR NOT UI_SHELL_GLES_FOUND)
    message(FATAL_ERROR "UI shell is enabled, but SDL2/GLES was not found.")
  endif()
  set(imgui_dir "${CMAKE_SOURCE_DIR}/third_party/imgui")
  set(AGENTLUO_UI_SHELL_CORE_SOURCES
    mod_ui_shell/builtin_plugins/builtin_plugins.cpp
    mod_ui_shell/builtin_plugins/hud_plugins.cpp
    mod_ui_shell/builtin_plugins/chat_plugin.cpp
    mod_ui_shell/builtin_plugins/call_plugin.cpp
    mod_ui_shell/builtin_plugins/dynamics_plugin.cpp
    mod_ui_shell/builtin_plugins/auth_plugin.cpp
    mod_ui_shell/builtin_plugins/sensors_plugin.cpp
    mod_ui_shell/builtin_plugins/settings_plugin.cpp
    mod_ui_shell/builtin_plugins/stage_plugins.cpp
    mod_ui_shell/src/theme.cpp
    mod_ui_shell/src/layout_store.cpp
    mod_ui_shell/src/schema_renderer.cpp
    mod_ui_shell/src/shell_core.cpp
    mod_ui_shell/src/ui_icons.cpp
    mod_ui_shell/src/layout_engine.cpp
    mod_ui_shell/src/plugin_registry.cpp
    mod_ui_shell/src/chrome_renderer.cpp
    mod_ui_shell/src/surface_renderer.cpp
    mod_ui_shell/src/schema_validator.cpp
    mod_ui_shell/src/schema_input_state.cpp
    mod_ui_shell/src/schema_widgets.cpp)
  list(TRANSFORM AGENTLUO_UI_SHELL_CORE_SOURCES PREPEND "${CMAKE_CURRENT_SOURCE_DIR}/")
  list(APPEND AGENTLUO_UI_SHELL_CORE_SOURCES
    "${imgui_dir}/imgui.cpp" "${imgui_dir}/imgui_draw.cpp"
    "${imgui_dir}/imgui_tables.cpp" "${imgui_dir}/imgui_widgets.cpp")
  if(AGENTLUO_BUILD_TESTS OR AGENTLUO_BUILD_TOOLS)
    add_library(ui_shell_cpu STATIC ${AGENTLUO_UI_SHELL_CORE_SOURCES})
    target_include_directories(ui_shell_cpu PUBLIC mod_ui_shell/include "${imgui_dir}")
    target_compile_definitions(ui_shell_cpu PRIVATE AGENTLUO_UI_CONFIG_DIR="${CMAKE_INSTALL_FULL_DATADIR}/agentluo")
    target_link_libraries(ui_shell_cpu PUBLIC agentluo_support)
  endif()
  target_sources(mod_ui_shell PRIVATE ${AGENTLUO_UI_SHELL_CORE_SOURCES}
    mod_ui_shell/src/ui_state_store.cpp
    mod_ui_shell/src/action_router.cpp
    mod_ui_shell/src/async_bridge.cpp
    mod_ui_shell/src/sdl_imgui_host.cpp
    "${imgui_dir}/backends/imgui_impl_sdl2.cpp"
    "${imgui_dir}/backends/imgui_impl_opengl3.cpp")
  target_include_directories(mod_ui_shell PRIVATE "${imgui_dir}" "${CMAKE_CURRENT_SOURCE_DIR}/mod_ui_shell/include")
  target_compile_definitions(mod_ui_shell PRIVATE IMGUI_IMPL_OPENGL_ES3
    AGENTLUO_UI_CONFIG_DIR="${CMAKE_INSTALL_FULL_DATADIR}/agentluo")
  target_link_libraries(mod_ui_shell PRIVATE PkgConfig::UI_SHELL_SDL PkgConfig::UI_SHELL_GLES)
  # Isolate ImGui globals from any other plugin and permit real dlclose/reload.
  set_target_properties(mod_ui_shell PROPERTIES CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN YES)
  if(AGENTLUO_DYNAMIC_MODULES AND CMAKE_CXX_COMPILER_ID STREQUAL "GNU")
    target_compile_options(mod_ui_shell PRIVATE -fno-gnu-unique)
  endif()
endif()
if(has_cubism)
  agentluo_install_cubism_core("${cubism_core}")
endif()

if(NOT AGENTLUO_DYNAMIC_MODULES)
  set(static_declarations "#include <agentluo/kernel/module_manager.hpp>\n")
  set(static_body "void agentluo_register_profile_modules(agentluo::ModuleManager& manager) {\n")
  foreach(id IN LISTS enabled_modules)
    string(APPEND static_declarations "extern \"C\" agentluo::IModule* agentluo_create_${id}();\n")
    string(APPEND static_body "  manager.register_factory(\"${id}\", agentluo_create_${id});\n")
  endforeach()
  string(APPEND static_body "}\n")
  file(CONFIGURE OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/static_modules.cpp" CONTENT "${static_declarations}${static_body}")
  add_library(agentluo_static_modules STATIC "${CMAKE_CURRENT_BINARY_DIR}/static_modules.cpp")
  target_link_libraries(agentluo_static_modules PUBLIC agentluo_kernel ${profile_targets})
  set(profile_targets agentluo_static_modules)
endif()
set(AGENTLUO_PROFILE_MODULE_TARGETS ${profile_targets} PARENT_SCOPE)
agentluo_validate_imported_dependencies()
