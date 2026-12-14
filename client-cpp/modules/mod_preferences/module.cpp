#include "limits.hpp"
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/preferences.hpp>
#include <agentluo/support/async_result.hpp>
#include <agentluo/support/async_service.hpp>
#include <agentluo/support/auth/authorized_request.hpp>
#include <agentluo/support/module_config.hpp>
#include <optional>

namespace agentluo::preferences_detail {
constexpr long kDefaultTimeoutMs = 10000;
constexpr long kMinimumTimeoutMs = 100;
constexpr long kMaximumTimeoutMs = 300000;
constexpr http::ResponseLimits kPreferenceResponseLimits{
    kResponseBytes, kResponseBytes, 64 * 1024, 64 * 1024};

class Preferences final : public IPreferencesService {
    ResourceIdentity identity_ = current_resource_identity();
    std::shared_ptr<IAuthService> auth_;
    std::shared_ptr<auth_session::State> session_;
    EventBus& events_;
    long timeout_ms_;
    std::string ca_file_;
    // 仅在服务工作线程访问；同账号重新登录也需要重新获取，普通刷新保留标记。
    std::optional<auth_session::Snapshot> fetched_identity_;
    ByteBudget budget_{kTotalWorkingBytes};
    std::mutex admission_mutex_;
    bool stopped_{};
    ServiceExecutor executor_;

    template <class Factory> auto request(const Json* preferences, Factory make_operation) {
        // 停止后同步拒绝。身份捕获放在准入锁外，避免事件回调重入时锁反转。
        {
            std::lock_guard lock(admission_mutex_);
            if (stopped_)
                throw std::runtime_error("service stopped");
        }
        return service_request([&] {
            const auto bytes = preferences ? json_bytes(*preferences) : 0;
            if (!auth_)
                throw std::runtime_error("authentication required");
            auto snapshot = auth_session::capture(*auth_, session_);
            auto lease = reserve_request(budget_, bytes);
            auto operation = make_operation();
            std::lock_guard lock(admission_mutex_);
            if (stopped_)
                throw std::runtime_error("service stopped");
            return executor_.submit([lease = std::move(lease), snapshot = std::move(snapshot),
                                     operation = std::move(operation)]() mutable {
                auto account = std::move(snapshot);
                auto current = std::move(operation);
                return current(account);
            }, bytes);
        }, identity_);
    }

    Json post(const auth_session::Snapshot& snapshot, const std::string& path, Json body) {
        AuthTokens tokens;
        {
            auto lock = auth_session::guard(*auth_, session_, snapshot);
            tokens = *auth_->tokens(); // 复用排队期间同一代已刷新的消息令牌。
        }
        body["username"] = snapshot.tokens.user_id;
        // 重试时正文令牌与 Bearer 必须一起更新。
        const auto send = [&] {
            body["token"] = tokens.message_token;
            return http::request("POST", snapshot.server + path, body, tokens.message_token,
                                 timeout_ms_, {}, ca_file_, kPreferenceResponseLimits);
        };
        http::Response response;
        try {
            response = send();
        } catch (const http::CapacityError& error) {
            if (error.status != 401)
                throw;
            response.status = 401;
        }
        if (response.status == 401) {
            tokens = auth_session::refresh(*auth_, session_, snapshot, tokens.message_token);
            response = send();
        }
        std::size_t nodes = 0;
        auto value = Json::parse(
            response.bytes,
            [&](int depth, Json::parse_event_t, Json&) {
                if (depth > 18 || ++nodes > 2048)
                    throw std::length_error("preferences response structure limit");
                return true;
            },
            false);
        if (value.is_discarded())
            value = Json{{"detail", response.bytes}};
        if (response.status < 200 || response.status >= 300)
            throw ProtocolError(response.status, std::move(value));
        return value;
    }

    Json fetch(const auth_session::Snapshot& snapshot) {
        auto body = post(snapshot, "/preference/get", Json::object());
        auto& preferences = body.at("preferences");
        if (!preferences.is_object())
            throw std::runtime_error("server preferences must be an object");
        json_bytes(preferences);
        auto lock = auth_session::guard(*auth_, session_, snapshot);
        fetched_identity_ = snapshot;
        return std::move(preferences);
    }

    void overwrite(const Json& preferences, bool force, const auth_session::Snapshot& snapshot) {
        if (!preferences.is_object())
            throw std::invalid_argument("preferences must be an object");
        if (preferences.contains("relationship") && !preferences.at("relationship").is_string())
            throw std::invalid_argument("relationship must be a string");
        {
            auto lock = auth_session::guard(*auth_, session_, snapshot);
            if (!force && (!fetched_identity_ || fetched_identity_->generation != snapshot.generation ||
                           fetched_identity_->server != snapshot.server ||
                           fetched_identity_->tokens.user_id != snapshot.tokens.user_id))
                throw std::logic_error("fetch_preferences must succeed before overwrite; use force=true to override");
        }
        post(snapshot, "/preference/overwrite", {{"preferences", preferences}});
        auto lock = auth_session::guard(*auth_, session_, snapshot);
        // 在身份屏障内发布，允许订阅者同步重入。
        events_.publish(PreferencesUpdatedEvent{preferences});
    }

  public:
    Preferences(std::shared_ptr<IAuthService> auth, EventBus& events, const Json& config,
                std::shared_ptr<auth_session::State> session)
        : auth_(std::move(auth)), session_(std::move(session)), events_(events),
          timeout_ms_(std::clamp(config.value("timeout_ms", kDefaultTimeoutMs), kMinimumTimeoutMs, kMaximumTimeoutMs)),
          ca_file_(config.value("ca_file", std::string{})) {
        if (!session_)
            throw std::runtime_error("internal authentication session missing");
    }

    void stop() {
        {
            std::lock_guard lock(admission_mutex_);
            stopped_ = true;
        }
        // 排空时不持有准入锁，已接受的操作仍可完成。
        executor_.stop();
    }

    std::future<Json> fetch_preferences() override {
        return request(nullptr, [this] {
            return [this](const auto& snapshot) { return fetch(snapshot); };
        });
    }

    std::future<void> overwrite_preferences(const Json& preferences, bool force) override {
        return request(&preferences, [&] {
            return [this, preferences, force](const auto& snapshot) { overwrite(preferences, force, snapshot); };
        });
    }
};

class PreferencesModule final : public IModule {
    std::shared_ptr<Preferences> service_;

  public:
    ModuleManifest manifest() const override {
        ModuleManifest manifest;
        manifest.id = "preferences";
        manifest.provides_services.push_back({IPreferencesService::kServiceId, 1});
        manifest.service_dependencies.push_back({IAuthService::kServiceId, 1, true});
        return manifest;
    }

    void init(ModuleContext& context) override {
        auto auth = context.services().find<IAuthService>();
        if (!auth)
            throw std::runtime_error("auth service missing");
        service_ = std::make_shared<Preferences>(auth, context.event_bus(), runtime_config(context),
                                                 auth_session::find(context.services()));
        context.services().register_service<IPreferencesService>(service_);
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
} // namespace agentluo::preferences_detail

#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(agentluo::preferences_detail::PreferencesModule)
#else
extern "C" agentluo::IModule* agentluo_create_preferences() {
    return new agentluo::preferences_detail::PreferencesModule;
}
#endif
