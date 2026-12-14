if(AGENTLUO_DYNAMIC_MODULES AND NOT UNIX)
  message(FATAL_ERROR "Dynamic modules require POSIX dlopen (Linux distribution builds are supported)")
endif()
set(kernel_kind STATIC)
if(AGENTLUO_DYNAMIC_MODULES)
  set(kernel_kind SHARED)
endif()
add_library(agentluo_kernel ${kernel_kind}
  logger.cpp event_bus.cpp service_registry.cpp
  module_manager.cpp module_context.cpp resource_scope.cpp
  internal/library_retirement.cpp internal/module_graph.cpp internal/module_lifecycle.cpp
  internal/module_loader.cpp internal/module_snapshot.cpp internal/module_transaction.cpp
  internal/owner_queue.cpp internal/pinned_task_executor.cpp)
target_compile_features(agentluo_kernel PUBLIC cxx_std_20)
target_include_directories(agentluo_kernel PUBLIC
  "$<BUILD_INTERFACE:${CMAKE_CURRENT_SOURCE_DIR}/include>"
  "$<INSTALL_INTERFACE:${CMAKE_INSTALL_INCLUDEDIR}>")
set_target_properties(agentluo_kernel PROPERTIES INSTALL_RPATH "\$ORIGIN")
target_link_libraries(agentluo_kernel PUBLIC Threads::Threads PRIVATE ${CMAKE_DL_LIBS})
target_compile_definitions(agentluo_kernel PUBLIC
  AGENTLUO_DYNAMIC_MODULES=$<BOOL:${AGENTLUO_DYNAMIC_MODULES}>)
if(CMAKE_CXX_COMPILER_ID MATCHES "GNU|Clang")
  target_compile_options(agentluo_kernel PRIVATE -Wall -Wextra -Wpedantic)
endif()

install(TARGETS agentluo_kernel EXPORT AgentLuoKernelTargets
  LIBRARY DESTINATION ${CMAKE_INSTALL_LIBDIR}/agentluo COMPONENT core
  ARCHIVE DESTINATION ${CMAKE_INSTALL_LIBDIR}/agentluo COMPONENT core)
install(DIRECTORY include/agentluo/kernel DESTINATION ${CMAKE_INSTALL_INCLUDEDIR}/agentluo
  COMPONENT core FILES_MATCHING PATTERN "*.hpp")
install(EXPORT AgentLuoKernelTargets NAMESPACE agentluo::
  DESTINATION ${CMAKE_INSTALL_LIBDIR}/cmake/AgentLuoKernel COMPONENT core)
install(FILES AgentLuoKernelConfig.cmake
  DESTINATION ${CMAKE_INSTALL_LIBDIR}/cmake/AgentLuoKernel COMPONENT core)
