# 无编译器、无目标执行的 pkg-config 隔离夹具；只在 Linux 统测中运行。
cmake_minimum_required(VERSION 3.21)
if(NOT CMAKE_HOST_SYSTEM_NAME STREQUAL "Linux")
  message(FATAL_ERROR "Run target dependency fixtures on Linux")
endif()
if(NOT AGENTLUO_SOURCE_DIR OR NOT AGENTLUO_TEST_BINARY_DIR)
  message(FATAL_ERROR "AGENTLUO_SOURCE_DIR and AGENTLUO_TEST_BINARY_DIR are required")
endif()
string(RANDOM LENGTH 12 ALPHABET 0123456789abcdef run_id)
set(workspace "${AGENTLUO_TEST_BINARY_DIR}/run-${run_id}")
file(MAKE_DIRECTORY "${workspace}/source" "${workspace}/host/include"
  "${workspace}/host/pkgconfig" "${workspace}/sysroot/usr/include"
  "${workspace}/sysroot/usr/lib/pkgconfig")
file(WRITE "${workspace}/sysroot/usr/lib/libtarget_fixture.so" "target-library-path-fixture\n")
file(WRITE "${workspace}/sysroot/usr/lib/pkgconfig/target-fixture.pc" [=[
prefix=/usr
libdir=${prefix}/lib
includedir=${prefix}/include
Name: target-fixture
Description: Target-only pkg-config fixture
Version: 1.0
Libs: -L${libdir} -ltarget_fixture
Cflags: -I${includedir}
]=])
file(WRITE "${workspace}/host/pkgconfig/target-fixture.pc" [=[
prefix=/host-leakage
Name: target-fixture
Description: Poisoned host fixture
Version: 99.0
Libs: -L${prefix}/lib -ltarget_fixture
Cflags: -I${prefix}/include
]=])
file(WRITE "${workspace}/source/CMakeLists.txt" [=[
cmake_minimum_required(VERSION 3.21)
project(TargetDependencyFixture LANGUAGES NONE)
set(CMAKE_CROSSCOMPILING TRUE)
set(CMAKE_SYSTEM_PROCESSOR aarch64)
set(ENV{PKG_CONFIG_PATH} "${WORKSPACE}/host/pkgconfig")
include("${AGENTLUO_SOURCE_DIR}/cmake/TargetDependencies.cmake")
find_package(PkgConfig REQUIRED)
pkg_check_modules(TARGET_FIXTURE REQUIRED IMPORTED_TARGET target-fixture)
if(NOT TARGET_FIXTURE_VERSION STREQUAL "1.0")
  message(FATAL_ERROR "Host pkg-config version leaked: ${TARGET_FIXTURE_VERSION}")
endif()
foreach(path IN LISTS TARGET_FIXTURE_INCLUDE_DIRS TARGET_FIXTURE_LIBRARY_DIRS)
  agentluo_validate_target_path("fixture" "${path}")
endforeach()
if(MODE STREQUAL "compile-option")
  target_compile_options(PkgConfig::TARGET_FIXTURE INTERFACE "-isystem${WORKSPACE}/host/include")
elseif(MODE STREQUAL "link-option")
  target_link_options(PkgConfig::TARGET_FIXTURE INTERFACE "-Wl,-rpath,${WORKSPACE}/host/lib")
elseif(MODE STREQUAL "generator-expression")
  target_include_directories(PkgConfig::TARGET_FIXTURE INTERFACE "$<BUILD_INTERFACE:${WORKSPACE}/host/include>")
elseif(MODE STREQUAL "noconfig-location")
  add_library(poisoned_target SHARED IMPORTED)
  set_target_properties(poisoned_target PROPERTIES IMPORTED_LOCATION_NOCONFIG "${WORKSPACE}/host/libbad.so")
endif()
agentluo_validate_imported_dependencies()
]=])

foreach(mode positive compile-option link-option generator-expression noconfig-location)
  execute_process(COMMAND "${CMAKE_COMMAND}" -S "${workspace}/source" -B "${workspace}/${mode}"
    "-DCMAKE_SYSROOT=${workspace}/sysroot" "-DWORKSPACE=${workspace}"
    "-DAGENTLUO_SOURCE_DIR=${AGENTLUO_SOURCE_DIR}" "-DMODE=${mode}"
    RESULT_VARIABLE result OUTPUT_VARIABLE output ERROR_VARIABLE error)
  string(REGEX REPLACE "[ \r\n\t]+" " " diagnostic "${output}\n${error}")
  if(mode STREQUAL "positive")
    if(NOT result EQUAL 0)
      message(FATAL_ERROR "Target lookup fixture failed: ${output}\n${error}")
    endif()
  elseif(result EQUAL 0 OR NOT diagnostic MATCHES "leaks outside target sysroot")
    message(FATAL_ERROR "Host path fixture did not reject ${mode}: ${output}\n${error}")
  endif()
endforeach()
message(STATUS "Target dependency isolation fixtures passed; no compiler or target ELF was executed")
