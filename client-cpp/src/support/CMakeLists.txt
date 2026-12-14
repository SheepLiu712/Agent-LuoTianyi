include(CMakePackageConfigHelpers)

add_library(agentluo_support INTERFACE)
target_compile_features(agentluo_support INTERFACE cxx_std_20)
target_include_directories(agentluo_support INTERFACE
  "$<BUILD_INTERFACE:${CMAKE_CURRENT_SOURCE_DIR}/include>"
  "$<INSTALL_INTERFACE:${CMAKE_INSTALL_INCLUDEDIR}>")
target_link_libraries(agentluo_support INTERFACE agentluo_kernel agentluo_contracts)

set(agentluo_support_headers
  include/agentluo/support/module_config.hpp
  include/agentluo/support/module_manifest_json.hpp
  include/agentluo/support/audio_format.hpp
  include/agentluo/support/sync/message_mapping.hpp
  include/agentluo/support/sync/message_time.hpp
  include/agentluo/support/sync/history_validator.hpp
  include/agentluo/support/sync/coverage.hpp
  include/agentluo/support/http_client.hpp
  include/agentluo/support/http_stream.hpp
  include/agentluo/support/storage_utils.hpp
  include/agentluo/support/private_file.hpp
  include/agentluo/support/atomic_file.hpp
  include/agentluo/support/async_service.hpp
  include/agentluo/support/async_result.hpp
  include/agentluo/support/byte_budget.hpp
  include/agentluo/support/json_budget.hpp
  include/agentluo/support/bounded_json_writer.hpp
  include/agentluo/support/auth/authorized_request.hpp
  include/agentluo/support/detail/curl_handle.hpp
  include/agentluo/support/auth/session.hpp
  include/agentluo/support/sync/bounded_executor.hpp
  include/agentluo/support/sync/sync_budget.hpp
  include/agentluo/support/sync/sync_wire.hpp
  include/agentluo/support/sync/session.hpp
)
foreach(header IN LISTS agentluo_support_headers)
  target_sources(agentluo_support INTERFACE "$<BUILD_INTERFACE:${CMAKE_CURRENT_SOURCE_DIR}/${header}>")
  get_filename_component(header_directory "${header}" DIRECTORY)
  string(REGEX REPLACE "^include/" "" header_directory "${header_directory}")
  install(FILES "${header}" DESTINATION "${CMAKE_INSTALL_INCLUDEDIR}/${header_directory}" COMPONENT core)
endforeach()

install(TARGETS agentluo_support agentluo_contracts EXPORT AgentLuoSupportTargets
  LIBRARY DESTINATION ${CMAKE_INSTALL_LIBDIR}/agentluo COMPONENT core
  ARCHIVE DESTINATION ${CMAKE_INSTALL_LIBDIR}/agentluo COMPONENT core)
install(EXPORT AgentLuoSupportTargets NAMESPACE agentluo::
  DESTINATION ${CMAKE_INSTALL_LIBDIR}/cmake/AgentLuoSupport COMPONENT core)

configure_package_config_file(
  "${CMAKE_CURRENT_SOURCE_DIR}/AgentLuoSupportConfig.cmake.in"
  "${CMAKE_CURRENT_BINARY_DIR}/AgentLuoSupportConfig.cmake"
  INSTALL_DESTINATION ${CMAKE_INSTALL_LIBDIR}/cmake/AgentLuoSupport)
write_basic_package_version_file(
  "${CMAKE_CURRENT_BINARY_DIR}/AgentLuoSupportConfigVersion.cmake"
  VERSION ${PROJECT_VERSION}
  COMPATIBILITY SameMajorVersion)
install(FILES
  "${CMAKE_CURRENT_BINARY_DIR}/AgentLuoSupportConfig.cmake"
  "${CMAKE_CURRENT_BINARY_DIR}/AgentLuoSupportConfigVersion.cmake"
  DESTINATION ${CMAKE_INSTALL_LIBDIR}/cmake/AgentLuoSupport COMPONENT core)
