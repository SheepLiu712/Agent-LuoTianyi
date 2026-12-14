# Embed the adapter in the IX archive so standalone module links use it too.
target_sources(ixwebsocket PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/ix_dns_adapter.cpp")
target_include_directories(ixwebsocket PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
target_link_libraries(ixwebsocket PRIVATE agentluo_kernel)
agentluo_enable_ix_dns_lifetime()
