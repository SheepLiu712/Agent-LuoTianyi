#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/local_ux.hpp>
#include <agentluo/contracts/media.hpp>
#include <agentluo/contracts/sync.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <cstdint>
#include <future>
#include <optional>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include "persistence.hpp"
#include <agentluo/support/byte_budget.hpp>
#include "validation.hpp"
#include <agentluo/support/async_result.hpp>
#include <agentluo/support/async_service.hpp>
#include <agentluo/kernel/module.hpp>
#include <agentluo/support/private_file.hpp>
#include <agentluo/support/module_config.hpp>
#include <mutex>

namespace agentluo::local_ux_detail {
constexpr std::uint64_t kDefaultQuotaMib = 512;

class LocalUx final : public ILocalUxService {
    ResourceIdentity identity_ = current_resource_identity();
    ServiceRegistry& services_;
    std::filesystem::path path_;
    Json data_ = {{"drafts", Json::object()},
                  {"anchors", Json::object()},
                  {"prompts", Json::array()},
                  {"quota_mib", kDefaultQuotaMib}};
    ServiceExecutor executor_;
    ByteBudget request_budget_{512 * 1024};
    std::mutex admission_mutex_;
    bool stopped_{};

    template <class Operation> auto request(Operation operation) {
        // 与 shutdown 串行化整个准入过程，停止错误须在异常转 future 之前同步抛出。
        std::lock_guard lock(admission_mutex_);
        if (stopped_)
            throw std::runtime_error("service stopped");
        return service_request(std::move(operation), identity_);
    }

    template <class Function> auto submit(std::size_t bytes, Function make_operation) {
        // 先准入再构造闭包；额度随 future 保留，覆盖执行中与结果仍被调用方持有的阶段。
        auto lease = request_budget_.acquire(bytes + 4096);
        auto operation = make_operation();
        return executor_.submit(
            [lease = std::move(lease), operation = std::move(operation)]() mutable {
                auto current = std::move(operation);
                return current();
            },
            bytes);
    }

    void update(const char* collection, const std::string& key, Json value, bool erase = false) {
        auto& entries = data_.at(collection);
        const auto found = entries.find(key);
        const bool existed = found != entries.end();
        Json previous;
        if (existed)
            previous = std::move(found.value());
        try {
            if (erase)
                entries.erase(key);
            else
                entries[key] = std::move(value);
            persist(path_, data_);
        } catch (...) {
            if (existed)
                entries[key] = std::move(previous);
            else
                entries.erase(key);
            throw;
        }
    }

    void update(const char* key, Json value) {
        Json previous = std::move(data_.at(key));
        try {
            data_[key] = std::move(value);
            persist(path_, data_);
        } catch (...) {
            data_[key] = std::move(previous);
            throw;
        }
    }

    void load() {
        if (!std::filesystem::exists(path_))
            return;
        data_ = read_saved(path_);
    }

    void apply_quota(ISyncService& sync) {
        sync.set_cache_quota_mib(data_.at("quota_mib").get<std::uint64_t>()).get();
    }

  public:
    LocalUx(ServiceRegistry& services, const Json& config) : services_(services) {
        const auto directory = config.contains("data_dir")
                                   ? std::filesystem::path(config.at("data_dir").get<std::string>())
                                   : private_file::home() / ".config/agentluo-cpp";
        path_ = directory / "local_ux.json";
        load();
    }

    void shutdown() {
        {
            std::lock_guard lock(admission_mutex_);
            stopped_ = true;
        }
        // 排空时不持有准入锁，已接受的操作仍可完成。
        executor_.stop();
    }

    std::future<void> save_draft(std::string account, std::string text, std::string image) override {
        return request([&] {
            check_account(account);
            if (text.size() > kMaximumDraftBytes || image.size() > kMaximumPathBytes)
                throw std::length_error("draft or staged image path byte limit");
            const auto retained_bytes = account.capacity() + text.capacity() + image.capacity();
            return submit(3 * retained_bytes, [&] {
                return
                    [this, account = std::move(account), text = std::move(text), image = std::move(image)]() mutable {
                        Json draft = Json::object();
                        draft["text"] = std::move(text);
                        draft["staged_image_path"] = std::move(image);
                        update("drafts", account, std::move(draft));
                    };
            });
        });
    }

    std::future<std::optional<LocalDraft>> load_draft(std::string account) override {
        return request([&] {
            check_account(account);
            return submit(2 * kMaximumDraftBytes + account.capacity(), [&] {
                return [this, account = std::move(account)]() -> std::optional<LocalDraft> {
                    if (!data_["drafts"].contains(account))
                        return {};
                    const auto& draft = data_["drafts"][account];
                    return LocalDraft{draft.at("text"), draft.at("staged_image_path")};
                };
            });
        });
    }

    std::future<void> clear_draft(std::string account) override {
        return request([&] {
            check_account(account);
            return submit(account.capacity(), [&] {
                return [this, account = std::move(account)] {
                    update("drafts", account, nullptr, true);
                };
            });
        });
    }

    std::future<void> set_reading_anchor(std::string account, std::string uuid) override {
        return request([&] {
            check_account(account);
            if (uuid.size() > kMaximumAnchorBytes)
                throw std::length_error("anchor byte limit");
            return submit(2 * (account.capacity() + uuid.capacity()), [&] {
                return [this, account = std::move(account), uuid = std::move(uuid)] {
                    update("anchors", account, uuid);
                };
            });
        });
    }

    std::future<std::string> get_reading_anchor(std::string account) override {
        return request([&] {
            check_account(account);
            return submit(account.capacity() + kMaximumAnchorBytes, [&] {
                return [this, account = std::move(account)] {
                    return data_["anchors"].value(account, std::string{});
                };
            });
        });
    }

    std::future<std::vector<std::string>> list_quick_prompts() override {
        return request([&] {
            return submit(4096, [&] {
                return [this] {
                    return data_["prompts"].get<std::vector<std::string>>();
                };
            });
        });
    }

    std::future<void> set_quick_prompts(std::vector<std::string> prompts) override {
        return request([&] {
            check_prompts(prompts);
            return submit(16384, [&] {
                return [this, prompts = std::move(prompts)] {
                    update("prompts", prompts);
                };
            });
        });
    }

    std::future<MediaCacheStats> cache_stats() override {
        return request([&] {
            return submit(4096, [&] {
                return [this] {
                    auto sync = services_.find<ISyncService>();
                    if (!sync)
                        return MediaCacheStats{};
                    apply_quota(*sync);
                    return sync->cache_stats().get();
                };
            });
        });
    }

    std::future<void> set_cache_quota_mib(std::uint64_t quota_mib) override {
        return request([&] {
            return submit(4096, [&] {
                return [this, quota_mib] {
                    if (quota_mib > kMaximumQuotaMib)
                        throw std::invalid_argument("quota overflow");
                    update("quota_mib", quota_mib);
                    if (auto sync = services_.find<ISyncService>())
                        apply_quota(*sync);
                };
            });
        });
    }

    std::future<void> prune_cache(std::string scope) override {
        return request([&] {
            if (scope.size() > 32 || scope.capacity() > 64)
                throw std::length_error("cache scope byte limit");
            return submit(4096, [&] {
                return [this, scope = std::move(scope)] {
                    if (scope != "all" && scope != "image" && scope != "user_audio")
                        throw std::invalid_argument(
                            "assistant_tts is protected; scope must be all, image or user_audio");
                    if (auto sync = services_.find<ISyncService>()) {
                        apply_quota(*sync);
                        sync->prune_cache(scope).get();
                    }
                };
            });
        });
    }
};

class LocalUxModule final : public IModule {
    std::shared_ptr<LocalUx> service_;

  public:
    ModuleManifest manifest() const override {
        ModuleManifest manifest{"local_ux"};
        manifest.provides_services.push_back({ILocalUxService::kServiceId, 1});
        manifest.service_dependencies.push_back({ISyncService::kServiceId, 1, false});
        return manifest;
    }

    void init(ModuleContext& context) override {
        service_ = std::make_shared<LocalUx>(context.services(), runtime_config(context));
        context.services().register_service<ILocalUxService>(service_);
    }

    void start() override {
    }
    void stop() override {
        if (service_)
            service_->shutdown();
    }
    void shutdown() override {
        service_.reset();
    }
};
} // namespace agentluo::local_ux_detail

#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(agentluo::local_ux_detail::LocalUxModule)
#else
extern "C" agentluo::IModule* agentluo_create_local_ux() {
    return new agentluo::local_ux_detail::LocalUxModule;
}
#endif
