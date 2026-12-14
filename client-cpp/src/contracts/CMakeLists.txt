add_library(agentluo_contracts INTERFACE)
target_compile_features(agentluo_contracts INTERFACE cxx_std_20)
target_include_directories(agentluo_contracts INTERFACE
  "$<BUILD_INTERFACE:${CMAKE_CURRENT_SOURCE_DIR}/include>"
  "$<BUILD_INTERFACE:${PROJECT_SOURCE_DIR}/src/kernel/include>"
  "$<INSTALL_INTERFACE:${CMAKE_INSTALL_INCLUDEDIR}>")
target_link_libraries(agentluo_contracts INTERFACE nlohmann_json::nlohmann_json)
install(DIRECTORY include/agentluo/contracts DESTINATION ${CMAKE_INSTALL_INCLUDEDIR}/agentluo
  COMPONENT core FILES_MATCHING PATTERN "*.hpp")
