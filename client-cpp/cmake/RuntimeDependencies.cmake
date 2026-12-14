# IX 只在函数作用域关闭共享构建，保留外层普通变量及缓存值。
function(agentluo_add_ixwebsocket)
  set(BUILD_SHARED_LIBS OFF)
  add_subdirectory("${CMAKE_SOURCE_DIR}/third_party/IXWebSocket" third_party/IXWebSocket)
  get_target_property(ix_kind ixwebsocket TYPE)
  if(NOT ix_kind STREQUAL "STATIC_LIBRARY")
    message(FATAL_ERROR "AgentLuo requires IXWebSocket to be embedded as a static library")
  endif()
endfunction()

# Replace only private translation units, with checked anchors. Never patch the
# ignored vendor tree: a clean checkout/deployment regenerates these sources.
function(agentluo_enable_ix_dns_lifetime)
  get_target_property(ix_source_dir ixwebsocket SOURCE_DIR)
  get_target_property(ix_sources ixwebsocket SOURCES)
  set(output_dir "${CMAKE_CURRENT_BINARY_DIR}/agentluo-ix-lifetime")
  file(MAKE_DIRECTORY "${output_dir}")
  foreach(unit IXDNSLookup IXWebSocket)
    set(original "${ix_source_dir}/ixwebsocket/${unit}.cpp")
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${original}")
    file(READ "${original}" text)
    if(unit STREQUAL "IXDNSLookup")
      set(anchor "std::thread(&DNSLookup::run, self, hostname, port).detach();")
      set(replacement [=[if (!agentluo::ix_detail::start_dns_worker([self, hostname, port] {
            DNSLookup::run(self, hostname, port);
        }))
        {
            errMsg = "DNS worker unavailable (capacity or module identity)";
            return nullptr;
        }]=])
      set(extra_include "#include \"ix_dns_adapter.hpp\"")
    else()
      set(anchor "_thread = std::thread(&WebSocket::run, this);")
      set(replacement [=[_thread = std::thread([this, identity = agentluo::current_resource_identity()] {
            agentluo::ResourceScope scope(identity);
            run();
        });]=])
      set(extra_include "#include <agentluo/kernel/resource_scope.hpp>")
    endif()
    # Require exactly one anchor, so upstream changes cannot silently disable
    # the safety patch or accidentally leave an unprotected second worker.
    string(FIND "${text}" "${anchor}" first)
    if(first EQUAL -1)
      message(FATAL_ERROR "IX lifetime patch: missing ${unit} anchor; review vendored source")
    endif()
    string(REPLACE "${anchor}" "" without_anchor "${text}")
    string(LENGTH "${text}" before_length)
    string(LENGTH "${without_anchor}" after_length)
    string(LENGTH "${anchor}" anchor_length)
    math(EXPR removed_length "${before_length} - ${after_length}")
    if(NOT removed_length EQUAL anchor_length)
      message(FATAL_ERROR "IX lifetime patch: ambiguous ${unit} anchor")
    endif()
    string(REPLACE "${anchor}" "${replacement}" text "${text}")
    set(patched_text "${extra_include}\n${text}")
    # file(CONFIGURE) avoids recompiling unchanged generated translation units.
    file(CONFIGURE OUTPUT "${output_dir}/${unit}.cpp" CONTENT "@patched_text@" @ONLY)
    set(found_source OFF)
    set(updated_sources)
    foreach(source IN LISTS ix_sources)
      if(source STREQUAL "ixwebsocket/${unit}.cpp" OR source STREQUAL "${original}")
        list(APPEND updated_sources "${output_dir}/${unit}.cpp")
        set(found_source ON)
      else()
        list(APPEND updated_sources "${source}")
      endif()
    endforeach()
    if(NOT found_source)
      message(FATAL_ERROR "IX lifetime patch: ${unit} is not in ixwebsocket SOURCES")
    endif()
    set(ix_sources "${updated_sources}")
  endforeach()
  set_property(TARGET ixwebsocket PROPERTY SOURCES "${ix_sources}")
  target_include_directories(ixwebsocket PRIVATE "${ix_source_dir}/ixwebsocket")
  # Keep each embedded IX implementation local to its own DSO (no ELF symbol
  # interposition onto a different module whose identity would not protect it).
  set_target_properties(ixwebsocket PROPERTIES
    CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN YES)
endfunction()

# 静态模块进入 core 宿主，共享运行库必须与宿主组件一起安装。
function(agentluo_install_cubism_core core_file)
  if(AGENTLUO_DYNAMIC_MODULES)
    install(FILES "${core_file}" DESTINATION ${CMAKE_INSTALL_LIBDIR}/agentluo/modules COMPONENT live2d)
  else()
    install(FILES "${core_file}" DESTINATION ${CMAKE_INSTALL_LIBDIR}/agentluo COMPONENT core)
  endif()
endfunction()
