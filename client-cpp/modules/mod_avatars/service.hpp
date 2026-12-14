#pragma once
#include "avatar_http.hpp"
#include "cache_store.hpp"
#include "request_budget.hpp"
#include <agentluo/kernel/event_bus.hpp>
#include <agentluo/support/async_result.hpp>
#include <agentluo/support/async_service.hpp>

namespace agentluo::avatars_detail {
class Avatars final : public IAvatarService {
    ResourceIdentity identity_ = current_resource_identity();
    std::shared_ptr<IAuthService> auth_;
    std::shared_ptr<auth_session::State> session_;
    EventBus& events_;
    std::atomic<bool> cancelled_{};
    AvatarHttp http_;
    CacheStore cache_;
    Budget budget_;
    std::mutex admission_mutex_;
    ServiceExecutor executor_;

    template <class Operation> std::future<AvatarSnapshot> submit(std::size_t bytes, Operation operation) {
        auto lease = budget_.acquire(bytes + 4 * kMetadataBytes);
        if (!auth_ || !session_)
            throw std::runtime_error("authentication required");
        auto snapshot = auth_session::capture(*auth_, session_);
        check_session(snapshot);
        // 事件可重入服务，捕获身份与工作线程等待均在准入锁外。
        std::lock_guard lock(admission_mutex_);
        if (cancelled_)
            throw std::runtime_error("service stopped");
        return executor_.submit([this, lease = std::move(lease), snapshot = std::move(snapshot),
                                 operation = std::move(operation)]() mutable {
            try {
                auto current = std::move(operation);
                auto account = std::move(snapshot);
                {
                    auto guard = auth_session::guard(*auth_, session_, account);
                }
                cache_.load(account);
                auto result = current(account);
                lease->shrink(kMaximumAvatarResponseBytes);
                return result;
            } catch (...) {
                lease->shrink(kMaximumAvatarResponseBytes);
                throw;
            }
        });
    }

    AvatarSnapshot synchronize(bool force, const auth_session::Snapshot& snapshot) {
        auto response = http_.fetch(snapshot, force, cache_.snapshot().revision, cache_.sync_token());
        if (response.status == 304) {
            std::optional<std::string> token;
            if (auto header = response.headers.find("x-avatar-token"); header != response.headers.end()) {
                check_header(header->second, kTokenBytes);
                token = std::move(header->second);
            }
            auto lock = auth_session::guard(*auth_, session_, snapshot);
            cache_.not_modified(std::move(token));
        } else {
            auto next = decode(checked(std::move(response)));
            auto lock = auth_session::guard(*auth_, session_, snapshot);
            cache_.replace(std::move(next), false);
        }
        return cache_.snapshot();
    }

    AvatarSnapshot upload(const std::string& side, Json data, const auth_session::Snapshot& snapshot) {
        auto response = http_.upload(snapshot, side, std::move(data));
        auto next = decode(checked(std::move(response)));
        {
            auto lock = auth_session::guard(*auth_, session_, snapshot);
            cache_.replace(std::move(next), true);
            events_.publish(AvatarsUpdatedEvent{cache_.snapshot()});
        }
        return cache_.snapshot();
    }

  public:
    Avatars(std::shared_ptr<IAuthService> auth, std::shared_ptr<auth_session::State> session,
            EventBus& events, const Json& config)
        : auth_(std::move(auth)), session_(std::move(session)), events_(events),
          http_(auth_, session_, config, cancelled_), cache_(config) {}

    void stop() {
        {
            std::lock_guard lock(admission_mutex_);
            cancelled_ = true;
        }
        executor_.stop();
    }

    std::future<AvatarSnapshot> sync_avatars(bool force) override {
        return service_request([&] {
            if (cancelled_)
                throw std::runtime_error("service stopped");
            return submit(0, [this, force](const auto& snapshot) { return synchronize(force, snapshot); });
        }, identity_);
    }

    std::future<AvatarSnapshot> upload_avatar(std::string side, Json data) override {
        return service_request([&] {
            if (cancelled_)
                throw std::runtime_error("service stopped");
            const auto bytes = upload_bytes(side, data);
            return submit(bytes, [this, side = std::move(side), data = std::move(data)](const auto& snapshot) mutable {
                return upload(side, std::move(data), snapshot);
            });
        }, identity_);
    }
};
} // namespace agentluo::avatars_detail
