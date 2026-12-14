# 必须提供完整目标根文件系统，GCC 的 /usr/aarch64-linux-gnu 支持目录不够。
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR aarch64)
set(CMAKE_C_COMPILER aarch64-linux-gnu-gcc)
set(CMAKE_CXX_COMPILER aarch64-linux-gnu-g++)
set(AGENTLUO_SYSROOT "$ENV{AGENTLUO_SYSROOT}" CACHE PATH "Complete ARM64 target root filesystem")
if(NOT IS_DIRECTORY "${AGENTLUO_SYSROOT}/usr/include"
    OR NOT IS_DIRECTORY "${AGENTLUO_SYSROOT}/usr/lib")
  message(FATAL_ERROR "AGENTLUO_SYSROOT must contain a complete ARM64 rootfs with target development packages (usr/include and usr/lib). A GCC support prefix is not a sysroot.")
endif()
file(REAL_PATH "${AGENTLUO_SYSROOT}" target_sysroot)
if(target_sysroot STREQUAL "/")
  message(FATAL_ERROR "Cross builds require an isolated target rootfs, not /; use native presets on the target.")
endif()
set(CMAKE_SYSROOT "${target_sysroot}")
set(CMAKE_FIND_ROOT_PATH "${target_sysroot}")
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)
set(CMAKE_FIND_USE_PACKAGE_REGISTRY OFF)
set(CMAKE_FIND_USE_SYSTEM_PACKAGE_REGISTRY OFF)
set(PKG_CONFIG_USE_CMAKE_PREFIX_PATH FALSE CACHE BOOL "Do not search host CMake prefixes" FORCE)
set(target_pkgconfig_dirs
  "${target_sysroot}/usr/lib/aarch64-linux-gnu/pkgconfig"
  "${target_sysroot}/usr/lib/pkgconfig"
  "${target_sysroot}/usr/share/pkgconfig"
  "${target_sysroot}/lib/aarch64-linux-gnu/pkgconfig")
list(JOIN target_pkgconfig_dirs ":" target_pkgconfig_path)
set(ENV{PKG_CONFIG_LIBDIR} "${target_pkgconfig_path}")
set(ENV{PKG_CONFIG_SYSROOT_DIR} "${target_sysroot}")
set(ENV{PKG_CONFIG_PATH} "")
# 防止调用者的工具参数和系统 include 白名单绕过目标路径过滤。
set(PKG_CONFIG_ARGN "" CACHE STRING "Target pkg-config arguments" FORCE)
set(ENV{PKG_CONFIG_SYSTEM_INCLUDE_PATH} "${target_sysroot}/usr/include")
set(ENV{PKG_CONFIG_SYSTEM_LIBRARY_PATH} "${target_sysroot}/usr/lib")
list(APPEND CMAKE_TRY_COMPILE_PLATFORM_VARIABLES AGENTLUO_SYSROOT)
