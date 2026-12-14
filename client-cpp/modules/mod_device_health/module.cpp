#include <agentluo/support/module_config.hpp>
#include <agentluo/contracts/device_health.hpp>
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/contracts/json.hpp>
#include <stdexcept>
#include "collector.hpp"
#include <chrono>
#include <condition_variable>
#include <mutex>
#include <thread>

namespace agentluo::device_health_detail {
class DeviceHealth final : public IDeviceHealthService {
    EventBus& events_;
    ResourceIdentity identity_ = current_resource_identity();
    HealthCollector collector_;
    std::chrono::milliseconds poll_interval_ms_;
    std::chrono::milliseconds alert_repeat_interval_;
    BudgetState previous_budget_;
    std::chrono::steady_clock::time_point last_alert_{};
    std::mutex mutex_;
    std::condition_variable wake_;
    std::thread worker_;
    bool stopped_{false}, sampled_{false};
    DeviceHealthSnapshot cached_;
    inline static thread_local const DeviceHealth* publishing_{};
    DeviceHealthSnapshot sample(bool force) {
        DeviceHealthSnapshot result;
        bool publish_alert = false;
        {
            std::lock_guard lock(mutex_);
            if (stopped_)
                throw std::runtime_error("device health stopped");
            if (!force && sampled_ && (poll_interval_ms_.count() > 0 || publishing_ == this))
                return cached_;
            BudgetState state;
            cached_ = collector_.collect(state);
            sampled_ = true;
            result = cached_;
            const auto now = std::chrono::steady_clock::now();
            publish_alert = result.budget_exceeded &&
                            (state != previous_budget_ || now - last_alert_ >= alert_repeat_interval_);
            previous_budget_ = state;
            if (publish_alert)
                last_alert_ = now;
        }
        // 解锁后发布事件，允许 EventBus 回调重入查询缓存而不死锁。
        if (publish_alert || result.has_ambient_light) {
            struct PublishingGuard {
                const DeviceHealth*& slot_;
                const DeviceHealth* previous_;
                ~PublishingGuard() {
                    slot_ = previous_;
                }
            } guard{publishing_, publishing_};
            publishing_ = this;
            ResourceScope scope(identity_);
            if (publish_alert)
                events_.publish(ResourceBudgetAlertEvent{result.alerts, result});
            if (result.has_ambient_light)
                events_.publish(SensorEvent{"ambient_light", {{"lux", result.ambient_lux}}});
        }
        return result;
    }

  public:
    DeviceHealth(ModuleContext& context, const agentluo::Json& config)
        : events_(context.event_bus()), collector_(context, config),
          poll_interval_ms_(config.value("poll_interval_ms", 1000LL)),
          alert_repeat_interval_(config.value("alert_repeat_interval_ms", 60000LL)) {
        if (poll_interval_ms_.count() < 0 || alert_repeat_interval_.count() < 0)
            throw std::invalid_argument("device health intervals must be nonnegative");
    }

    ~DeviceHealth() override {
        stop();
    }

    void start() {
        sample(true);
        if (poll_interval_ms_.count() == 0)
            return;
        worker_ = std::thread([this] {
            ResourceScope scope(identity_);
            std::unique_lock lock(mutex_);
            while (!wake_.wait_for(lock, poll_interval_ms_, [this] {
                return stopped_;
            })) {
                lock.unlock();
                try {
                    sample(true);
                } catch (const std::exception& error) {
                    {
                        std::lock_guard guard(mutex_);
                        if (stopped_)
                            return;
                    }
                    events_.publish(SystemAlertEvent{"warning", "DEVICE_HEALTH_SAMPLE", error.what()});
                }
                lock.lock();
            }
        });
    }

    void stop() {
        {
            std::lock_guard lock(mutex_);
            stopped_ = true;
        }
        wake_.notify_all();
        if (worker_.joinable())
            worker_.join();
    }

    DeviceHealthSnapshot snapshot() override {
        return sample(false);
    }

    Json snapshot_json() override {
        return Json(snapshot());
    }

    Json budget_config() const override {
        return collector_.budget_config();
    }
};

class DeviceHealthModule final : public IModule {
    ModuleContext* context_{};
    std::shared_ptr<DeviceHealth> service_;

  public:
    ModuleManifest manifest() const override {
        ModuleManifest manifest{"device_health"};
        manifest.provides_services = {{IDeviceHealthService::kServiceId, 1}};
        return manifest;
    }

    void init(ModuleContext& context) override {
        context_ = &context;
        service_ = std::make_shared<DeviceHealth>(context, module_config(context));
    }

    void start() override {
        context_->services().register_service<IDeviceHealthService>(service_);
        service_->start();
    }

    void stop() override {
        if (service_)
            service_->stop();
        if (context_)
            context_->services().unregister_service<IDeviceHealthService>();
        service_.reset();
    }

    void shutdown() override {
        stop();
        context_ = nullptr;
    }
};
} // namespace agentluo::device_health_detail
#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(agentluo::device_health_detail::DeviceHealthModule)
#else
extern "C" agentluo::IModule* agentluo_create_device_health() {
    return new agentluo::device_health_detail::DeviceHealthModule;
}
#endif
