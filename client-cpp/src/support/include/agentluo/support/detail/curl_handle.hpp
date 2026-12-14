/**
 * 依赖 libcurl 与标准库环境变量接口，为项目 HTTP 调用配置通用且受限的 easy handle 选项。
 */
#pragma once

#include <cstdlib>
#include <curl/curl.h>
#include <string>

namespace agentluo::detail {

inline void configure_curl_handle(CURL* handle, long timeout_ms, long connect_timeout_ms, const std::string& ca_file) {
    // NOSIGNAL 保护多线程宿主；同步 resolver 的 DNS 阶段仍可能不受以下超时约束。
    // IXWebSocket 的异步 DNS 开关不能证明 libcurl 带有 CURL_VERSION_ASYNCHDNS。
    curl_easy_setopt(handle, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(handle, CURLOPT_TIMEOUT_MS, timeout_ms);
    curl_easy_setopt(handle, CURLOPT_CONNECTTIMEOUT_MS, connect_timeout_ms);
#if LIBCURL_VERSION_NUM >= 0x075500
    curl_easy_setopt(handle, CURLOPT_PROTOCOLS_STR, "http,https");
#else
    curl_easy_setopt(handle, CURLOPT_PROTOCOLS, CURLPROTO_HTTP | CURLPROTO_HTTPS);
#endif
    if (!ca_file.empty()) {
        curl_easy_setopt(handle, CURLOPT_CAINFO, ca_file.c_str());
    } else if (const char* environment_ca = std::getenv("AGENTLUO_CA_FILE"); environment_ca && *environment_ca) {
        curl_easy_setopt(handle, CURLOPT_CAINFO, environment_ca);
    }
}

}
