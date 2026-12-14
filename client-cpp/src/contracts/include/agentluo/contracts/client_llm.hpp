#pragma once
#include <agentluo/contracts/json.hpp>
#include <future>
#include <string>
#include <vector>

namespace agentluo {
struct ClientModelType {
    std::string id, name, model_kind;
    bool requires_json{}, requires_thinking{};
};

struct ClientLlmProviderConfig {
    std::string base_url, api_key, model;
    bool stream{true};
};

// 载荷保留 request_id/type/prompt/params；也接受 messages/options/type_id。
struct ClientLlmRequestEvent {
    static constexpr const char* kEventId = "agentluo.client_llm_request.v1";
    Json payload = Json::object();
};

struct ClientLlmCancelEvent {
    static constexpr const char* kEventId = "agentluo.client_llm_cancel.v1";
    Json payload = Json::object();
};

class IClientLlmService {
  public:
    static constexpr const char* kServiceId = "agentluo.client_llm.v1";
    virtual ~IClientLlmService() = default;
    virtual std::future<std::vector<ClientModelType>> fetch_model_types() = 0;
    // api_key/model 为空时禁用此类型；密钥仅保存在内存中。
    virtual void configure_provider(std::string type_id, ClientLlmProviderConfig provider) = 0;
    virtual std::vector<std::string> enabled_types() const = 0;
};
}
