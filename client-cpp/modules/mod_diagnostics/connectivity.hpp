#pragma once

#include <agentluo/contracts/diagnostics.hpp>
#include <cstddef>
#include <stdexcept>
#include <string>
#include <utility>
#include "redaction.hpp"
#include <agentluo/support/detail/curl_handle.hpp>
#include <agentluo/support/http_client.hpp>
#include <atomic>
#include <chrono>
#include <memory>

namespace agentluo::diagnostics_detail {
constexpr long kMaxProbeTimeoutMs = 120000;

inline std::string probe_error_category(CURLcode result) {
    switch (result) {
    case CURLE_COULDNT_RESOLVE_HOST:
    case CURLE_COULDNT_RESOLVE_PROXY:
        return "DNS";
    case CURLE_OPERATION_TIMEDOUT:
        return "TIMEOUT";
    case CURLE_SSL_CONNECT_ERROR:
    case CURLE_PEER_FAILED_VERIFICATION:
    case CURLE_SSL_CERTPROBLEM:
    case CURLE_SSL_CIPHER:
    case CURLE_SSL_CACERT_BADFILE:
    case CURLE_SSL_CRL_BADFILE:
    case CURLE_SSL_ISSUER_ERROR:
    case CURLE_SSL_PINNEDPUBKEYNOTMATCH:
    case CURLE_USE_SSL_FAILED:
    case CURLE_SSL_ENGINE_NOTFOUND:
    case CURLE_SSL_ENGINE_SETFAILED:
    case CURLE_SSL_ENGINE_INITFAILED:
    case CURLE_SSL_INVALIDCERTSTATUS:
    case CURLE_SSL_CLIENTCERT:
        return "TLS";
    case CURLE_HTTP_RETURNED_ERROR:
    case CURLE_HTTP2:
    case CURLE_HTTP2_STREAM:
    case CURLE_UNSUPPORTED_PROTOCOL:
    case CURLE_URL_MALFORMAT:
        return "HTTP";
    default:
        return "TCP";
    }
}

class ConnectivityProber {
    std::shared_ptr<std::atomic<bool>> stopped_;
    std::string ca_file_;
    std::size_t received_bytes_{};
    bool response_limit_exceeded_{};

    static std::size_t discard_body(char*, std::size_t size, std::size_t count, void* target) {
        auto& prober = *static_cast<ConnectivityProber*>(target);
        constexpr std::size_t maximum_probe_bytes = 64 * 1024;
        if (*prober.stopped_)
            return 0;
        if (size && count > (maximum_probe_bytes - prober.received_bytes_) / size) {
            prober.response_limit_exceeded_ = true;
            return 0;
        }
        const auto bytes = size * count;
        prober.received_bytes_ += bytes;
        return bytes;
    }

    static int check_cancelled(void* state, curl_off_t, curl_off_t, curl_off_t, curl_off_t) {
        return static_cast<std::atomic<bool>*>(state)->load() ? 1 : 0;
    }

    void configure(CURL* handle, const std::string& url, long timeout_ms, char* error) {
        agentluo::detail::configure_curl_handle(handle, timeout_ms, timeout_ms, ca_file_);
        curl_easy_setopt(handle, CURLOPT_URL, url.c_str());
        curl_easy_setopt(handle, CURLOPT_HTTPGET, 1L);
        curl_easy_setopt(handle, CURLOPT_ERRORBUFFER, error);
        curl_easy_setopt(handle, CURLOPT_WRITEFUNCTION, &discard_body);
        curl_easy_setopt(handle, CURLOPT_WRITEDATA, this);
        curl_easy_setopt(handle, CURLOPT_HEADERFUNCTION, &discard_body);
        curl_easy_setopt(handle, CURLOPT_HEADERDATA, this);
        curl_easy_setopt(handle, CURLOPT_NOPROGRESS, 0L);
        curl_easy_setopt(handle, CURLOPT_XFERINFOFUNCTION, &check_cancelled);
        curl_easy_setopt(handle, CURLOPT_XFERINFODATA, stopped_.get());
    }

  public:
    ConnectivityProber(std::shared_ptr<std::atomic<bool>> stopped, std::string ca_file)
        : stopped_(std::move(stopped)), ca_file_(std::move(ca_file)) {
    }

    agentluo::ConnectivityProbe probe(std::string url, long timeout_ms) {
        if (*stopped_)
            throw std::runtime_error("diagnostics stopped");
        if (timeout_ms < 1 || timeout_ms > kMaxProbeTimeoutMs)
            throw std::invalid_argument("timeout_ms must be 1..120000");
        received_bytes_ = 0;
        response_limit_exceeded_ = false;
        url = agentluo::http::base(std::move(url));
        if (!(url.starts_with("http://") || url.starts_with("https://")) || url.find('\0') != url.npos)
            throw std::invalid_argument("probe URL must be HTTP(S)");
        url += "/auth/public_key";

        agentluo::http::initialize();
        std::unique_ptr<CURL, decltype(&curl_easy_cleanup)> handle(curl_easy_init(), curl_easy_cleanup);
        if (!handle)
            throw std::runtime_error("curl init failed");
        char error[CURL_ERROR_SIZE]{};
        configure(handle.get(), url, timeout_ms, error);
        const auto start = std::chrono::steady_clock::now();
        const auto result = curl_easy_perform(handle.get());
        agentluo::ConnectivityProbe probe;
        probe.latency_ms =
            std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - start).count();
        curl_easy_getinfo(handle.get(), CURLINFO_RESPONSE_CODE, &probe.http_status);
        if (result == CURLE_OK) {
            probe.category = probe.http_status >= 200 && probe.http_status < 300 ? "OK" : "HTTP";
            probe.detail = "HTTP " + std::to_string(probe.http_status);
        } else if (response_limit_exceeded_) {
            probe.category = "HTTP";
            probe.detail = "HTTP probe response exceeds 65536 byte limit";
        } else {
            probe.category = probe_error_category(result);
            probe.detail = redact_log_sensitive(error[0] ? std::string(error) : curl_easy_strerror(result));
        }
        if (*stopped_)
            throw std::runtime_error("diagnostics stopped");
        return probe;
    }
};
} // namespace agentluo::diagnostics_detail
