#pragma once
#include <agentluo/contracts/json.hpp>
#include <cstdint>
#include <future>
#include <string>
#include <vector>

namespace agentluo {
struct ConnectivityProbe {
    std::string category, detail;
    long http_status{};
    std::int64_t latency_ms{};
};

struct CommandResult {
    bool ok{};
    std::string output;
    Json data = Json::object();
};

class IDiagnosticsService {
  public:
    static constexpr const char* kServiceId = "agentluo.diagnostics.v1";
    virtual ~IDiagnosticsService() = default;
    virtual std::future<ConnectivityProbe> probe_connectivity(std::string server_url, long timeout_ms = 3000) = 0;
    virtual void record_log(std::string level, std::string module, std::string message) = 0;
    virtual std::string redact_sensitive(std::string text) const = 0;
    virtual std::future<void> export_redacted_logs(std::string output_path) = 0;
    // 等待命令/脚本期间，所有者线程必须持续驱动 ModuleManager::tick_all。
    virtual std::future<CommandResult> execute_command(std::string line) = 0;
    virtual std::future<std::vector<CommandResult>> run_script(std::vector<std::string> lines) = 0;
};
}
