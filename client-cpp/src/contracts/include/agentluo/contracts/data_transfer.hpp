#pragma once
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <future>
#include <string>
#include <vector>

namespace agentluo {
struct ImportPreview {
    std::string preview_id;
    Json counts = Json::object(), warnings = Json::array();
};

class IDataTransferService {
  public:
    static constexpr const char* kServiceId = "agentluo.data_transfer.v1";
    virtual ~IDataTransferService() = default;
    virtual std::future<void> export_data(std::string scope, std::string format, std::string output_path) = 0;
    // source_format: auto/native/chatgpt/sillytavern/generic（独立于导出格式）。
    virtual std::future<ImportPreview> preview_import(std::string source_format,
                                                      std::string scope,
                                                      std::string character_id,
                                                      std::vector<std::byte> payload_bytes) = 0;
    // 保留服务端回执，包括 HTTP-200 下 success=false/committed=false 的失败。
    virtual std::future<Json>
    commit_import(std::string preview_id, std::string mode, bool confirm_replace, bool extract_memories) = 0;
    virtual std::future<void> download_backup(std::string backup_id, std::string output_path) = 0;
    virtual std::future<Json> reset_user_data() = 0;
};
}
