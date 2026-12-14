#include <agentluo/contracts/client_llm.hpp>
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <cstdint>
#include <future>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include "input_budget.hpp"
#include "jobs.hpp"
#include "openai_request.hpp"
#include "response_forwarder.hpp"
#include <agentluo/support/async_service.hpp>
#include <agentluo/support/http_stream.hpp>
#include <agentluo/kernel/module.hpp>
#include <agentluo/support/module_config.hpp>
#include <agentluo/support/byte_budget.hpp>
#include <agentluo/support/auth/session.hpp>
#include <deque>
#include <set>
#include <algorithm>
#include <atomic>
#include <map>
#include <memory>
#include <mutex>

namespace agentluo::client_llm_detail {
constexpr long kDefaultTimeoutMs = 60000;
constexpr long kMinimumTimeoutMs = 100;
constexpr long kMaximumTimeoutMs = 300000;
constexpr std::size_t kMaximumJobs = 8;
constexpr std::size_t kRememberedRequests = 2048;
// SSE 注释、空 delta 同样计入传输量，不能只限制拼接后的模型文本。
constexpr http::ResponseLimits kCompletionResponseLimits{.body_bytes = 8 * 1024 * 1024};

class ClientLlm final : public IClientLlmService {
    std::shared_ptr<IAuthService> auth_;
    ServiceRegistry& services_;
    std::shared_ptr<auth_session::State> auth_state_;
    ResourceIdentity identity_ = current_resource_identity();
    long timeout_ms_;
    std::string ca_file_;
    mutable std::mutex mutex_;
    bool stopped_{};
    std::atomic<std::uint64_t> transport_generation_{};
    std::map<std::string, ClientLlmProviderConfig> providers_;
    Jobs jobs_;
    std::set<std::string> seen_;
    std::deque<std::string> order_;
    ByteBudget input_budget_{kMaximumInputWorkingSet};
    Session session_;
    EventBus::Subscription request_;
    EventBus::Subscription cancel_;
    EventBus::Subscription connection_;
    ServiceExecutor executor_;

    Session current_session() const {
        Session session{transport_generation_.load(), auth_state_->generation.load(), {}};
        if (const auto tokens = auth_->tokens())
            session.account = auth_->server_url() + "\n" + tokens->user_id;
        return session;
    }

    bool current(const Session& session) const {
        return session.transport == transport_generation_ && session.authentication == auth_state_->generation;
    }

    void respond(const Json& response, const Session& session) {
        auto chat = services_.find<IChatService>();
        if (!chat || session != current_session() || !current(session))
            throw std::runtime_error("LLM session changed");
        chat->send_llm_response(response);
    }

    void reject(const Session& session, const std::string& id, const char* error, const char* detail) noexcept {
        try {
            respond({{"request_id", id}, {"done", true}, {"error", error}, {"detail", detail}}, session);
        } catch (...) {
            // A disconnected session has no reply channel.
        }
    }

    void request_completion(const std::string& request_id,
                            const Json& payload,
                            const ClientLlmProviderConfig& config,
                            const Job& job) {
        if (job.cancelled_ || !current(job.session_))
            throw std::runtime_error("request cancelled");
        const auto body = completion_body(payload, config);
        ResponseForwarder forwarder(request_id, payload, job.cancelled_, config.stream, [&](const Json& response) {
            respond(response, job.session_);
        });
        const auto response = http::stream_request(
            "POST",
            http::base(config.base_url) + "/chat/completions",
            body.dump(),
            "application/json",
            config.api_key,
            timeout_ms_,
            [&](auto bytes) {
                forwarder.feed(bytes);
            },
            &job.cancelled_,
            ca_file_,
            kCompletionResponseLimits);
        if (response.status < 200 || response.status >= 300)
            throw std::runtime_error("provider HTTP " + std::to_string(response.status));
        forwarder.finish();
    }

    void run(const Json& payload, const ClientLlmProviderConfig& config, const Job& job) noexcept {
        ResourceScope scope(identity_);
        try {
            request_completion(job.request_id_, payload, config, job);
        } catch (...) {
            if (job.cancelled_)
                reject(job.session_, job.request_id_, "CANCELLED", "request cancelled");
            else
                reject(job.session_, job.request_id_, "CLIENT_LLM_ERROR", "client provider request failed");
        }
    }

    void reset_session() {
        cancel_jobs(jobs_);
        seen_.clear();
        order_.clear();
    }

    bool duplicate(const std::string& id) const {
        // A long-running job can outlive its entry in the bounded history.
        return seen_.contains(id) || std::any_of(jobs_.begin(), jobs_.end(), [&](const auto& job) {
            return job->session_ == session_ && job->request_id_ == id;
        });
    }

    void launch_job(const Session& session, const std::string& id, Json payload,
                    const ClientLlmProviderConfig& config, ByteLease lease) {
        auto job = std::make_shared<Job>();
        job->session_ = session;
        job->request_id_ = id;
        jobs_.push_back(job);
        try {
            seen_.insert(id);
            order_.push_back(id);
            job->worker_ = std::thread([this, job, lease = std::move(lease), payload = std::move(payload), config] {
                run(payload, config, *job);
                job->finished_ = true;
            });
        } catch (...) {
            jobs_.pop_back();
            seen_.erase(id);
            if (!order_.empty() && order_.back() == id)
                order_.pop_back();
            throw;
        }
        if (order_.size() > kRememberedRequests) {
            seen_.erase(order_.front());
            order_.pop_front();
        }
    }

    bool prepare_session(const Session& session, const std::string& id) {
        Jobs finished;
        bool eligible;
        {
            std::lock_guard lock(mutex_);
            if (stopped_ || !current(session))
                return false;
            if (session != session_) {
                reset_session();
                session_ = session;
            }
            finished = take_finished_jobs(jobs_);
            eligible = !session.account.empty() && !duplicate(id);
        }
        join_jobs(finished);
        return eligible;
    }

    void accept(const Json& payload) {
        const auto session = current_session();
        const auto id_it = payload.find("request_id");
        const std::string empty;
        const auto& id = id_it != payload.end() && id_it->is_string() ? id_it->get_ref<const std::string&>() : empty;
        if (!prepare_session(session, id))
            return;
        if (id.empty())
            return reject(session, {}, "INVALID_REQUEST", "request_id is required");
        if (id.size() > 256)
            return reject(session, {}, "INPUT_TOO_LARGE", "request_id exceeds 256 bytes");
        std::size_t bytes;
        try {
            bytes = input_working_set(payload);
        } catch (const std::length_error& error) {
            return reject(session, id, "INPUT_TOO_LARGE", error.what());
        } catch (const std::exception&) {
            return reject(session, id, "INVALID_REQUEST", "invalid client model input");
        }
        const auto type = payload.find(payload.contains("type") ? "type" : "type_id");
        try {
            auto lease = input_budget_.acquire(bytes);
            Json copy = payload;
            std::unique_lock lock(mutex_);
            if (stopped_ || !current(session) || session != session_ || duplicate(id))
                return;
            const auto provider = type != payload.end() && type->is_string()
                                      ? providers_.find(type->get_ref<const std::string&>()) : providers_.end();
            if (provider == providers_.end()) {
                lock.unlock();
                return reject(session, id, "TYPE_NOT_CONFIGURED", "client model unavailable");
            }
            if (jobs_.size() >= kMaximumJobs) {
                lock.unlock();
                return reject(session, id, "CLIENT_BUSY", "client model job limit reached");
            }
            launch_job(session, id, std::move(copy), provider->second, std::move(lease));
        } catch (const std::length_error&) {
            reject(session, id, "INPUT_BUDGET_EXCEEDED", "client model input working set exhausted");
        } catch (const std::exception&) {
            reject(session, id, "CLIENT_BUSY", "client model worker unavailable");
        }
    }

    void cancel_request(const Json& payload) {
        const auto session = current_session();
        const auto id = payload.find("request_id");
        if (id == payload.end() || !id->is_string())
            return;
        std::lock_guard lock(mutex_);
        for (const auto& job : jobs_)
            if (job->session_ == session && job->request_id_ == id->get_ref<const std::string&>())
                job->cancelled_ = true;
    }

    void invalidate_transport() {
        std::lock_guard lock(mutex_);
        ++transport_generation_;
        reset_session();
    }

  public:
    ClientLlm(std::shared_ptr<IAuthService> auth, ServiceRegistry& services, const Json& config)
        : auth_(std::move(auth)), services_(services), auth_state_(auth_session::find(services)),
          timeout_ms_(std::clamp(config.value("timeout_ms", kDefaultTimeoutMs), kMinimumTimeoutMs, kMaximumTimeoutMs)),
          ca_file_(config.value("ca_file", std::string{})) {
    }

    ~ClientLlm() override {
        stop();
    }

    void subscribe(EventBus& events) {
        request_ = events.subscribe<ClientLlmRequestEvent>([this](const auto& event) {
            accept(event.payload);
        });
        cancel_ = events.subscribe<ClientLlmCancelEvent>([this](const auto& event) {
            cancel_request(event.payload);
        });
        connection_ = events.subscribe<ConnectionStateEvent>([this](const auto& event) {
            if (event.channel == "chat" && event.state == "disconnected")
                invalidate_transport();
        });
    }

    void stop() {
        Jobs jobs;
        {
            std::lock_guard lock(mutex_);
            if (stopped_)
                return;
            stopped_ = true;
            ++transport_generation_;
            cancel_jobs(jobs_);
            jobs.swap(jobs_);
            providers_.clear();
        }
        request_.reset();
        cancel_.reset();
        connection_.reset();
        join_jobs(jobs);
        executor_.stop();
    }

    std::future<std::vector<ClientModelType>> fetch_model_types() override {
        return executor_.submit([this] {
            auto body =
                http::authorized(*auth_, "GET", "/llm/client-model-types", nullptr, false, timeout_ms_, ca_file_)
                    .checked();
            const auto& items = body.is_array() ? body : body.at("types");
            std::vector<ClientModelType> result;
            for (const auto& item : items)
                result.push_back(model_type(item));
            return result;
        });
    }

    void configure_provider(std::string type, ClientLlmProviderConfig config) override {
        if (type.empty())
            throw std::invalid_argument("type_id is required");
        if (!config.api_key.empty() && !config.model.empty()) {
            if (!config.base_url.starts_with("http://") && !config.base_url.starts_with("https://"))
                throw std::invalid_argument("provider URL must be http or https");
            if (config.api_key.find_first_of("\r\n") != std::string::npos)
                throw std::invalid_argument("invalid provider key");
        }
        std::lock_guard lock(mutex_);
        if (stopped_)
            throw std::runtime_error("client LLM stopped");
        if (config.api_key.empty() || config.model.empty())
            providers_.erase(type);
        else
            providers_[std::move(type)] = std::move(config);
    }

    std::vector<std::string> enabled_types() const override {
        std::lock_guard lock(mutex_);
        std::vector<std::string> result;
        if (!stopped_) {
            for (const auto& [type, config] : providers_)
                result.push_back(type);
        }
        return result;
    }
};

class ClientLlmModule final : public IModule {
    std::shared_ptr<ClientLlm> service_;

  public:
    ModuleManifest manifest() const override {
        // 聊天传输先解析本服务，响应时再查找聊天服务，避免反向启动依赖形成环。
        ModuleManifest manifest{"client_llm"};
        manifest.provides_services.push_back({IClientLlmService::kServiceId, 1});
        manifest.service_dependencies.push_back({IAuthService::kServiceId, 1, true});
        return manifest;
    }

    void init(ModuleContext& context) override {
        auto auth = context.services().find<IAuthService>();
        if (!auth)
            throw std::runtime_error("auth service missing");
        service_ = std::make_shared<ClientLlm>(auth, context.services(), runtime_config(context));
        service_->subscribe(context.event_bus());
        context.services().register_service<IClientLlmService>(service_);
    }

    void start() override {
    }
    void stop() override {
        if (service_)
            service_->stop();
    }
    void shutdown() override {
        service_.reset();
    }
};
} // namespace agentluo::client_llm_detail

#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(agentluo::client_llm_detail::ClientLlmModule)
#else
extern "C" agentluo::IModule* agentluo_create_client_llm() {
    return new agentluo::client_llm_detail::ClientLlmModule;
}
#endif
