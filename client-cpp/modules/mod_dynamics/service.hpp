#pragma once
#include "dynamics_http.hpp"
#include <agentluo/kernel/event_bus.hpp>
#include <agentluo/support/async_result.hpp>
#include <agentluo/support/async_service.hpp>

namespace agentluo::dynamics_detail {
class Dynamics final : public IDynamicsService {
    ResourceIdentity identity_ = current_resource_identity();
    std::shared_ptr<IAuthService> auth_;
    std::shared_ptr<auth_session::State> session_;
    EventBus& events_;
    long timeout_ms_;
    std::string ca_file_;
    ByteBudget budget_{kTotalWorkingBytes};
    ServiceExecutor executor_;

    template <class Operation> auto submit(std::size_t bytes, Operation operation) {
        auto lease = reserve_request(budget_, bytes);
        if (!auth_)
            throw std::runtime_error("authentication required");
        auto snapshot = auth_session::capture(*auth_, session_);
        return executor_.submit([this, lease = std::move(lease), snapshot = std::move(snapshot),
                                 operation = std::move(operation)]() mutable {
            auto account = std::move(snapshot);
            auto current = std::move(operation);
            const DynamicsHttp request{*auth_, session_, account, timeout_ms_, ca_file_};
            if constexpr (std::is_void_v<std::invoke_result_t<Operation, const DynamicsHttp&>>) {
                current(request);
                auto lock = auth_session::guard(*auth_, session_, account);
            } else {
                auto result = current(request);
                auto lock = auth_session::guard(*auth_, session_, account);
                if constexpr (std::is_same_v<decltype(result), DynamicsUnreadStatus>)
                    events_.publish(DynamicsUnreadEvent{result});
                return result;
            }
        }, bytes);
    }

  public:
    Dynamics(std::shared_ptr<IAuthService> auth, std::shared_ptr<auth_session::State> session,
             EventBus& events, const Json& config)
        : auth_(std::move(auth)), session_(std::move(session)), events_(events),
          timeout_ms_(std::clamp(config.value("timeout_ms", 10000L), 100L, 300000L)),
          ca_file_(config.value("ca_file", std::string{})) {}

    void stop() { executor_.stop(); }

    std::future<Json> list_dynamics(std::size_t limit, std::string cursor) override {
        return service_request([&] {
            check_string(cursor, kIdentifierBytes);
            const auto bytes = cursor.capacity();
            return submit(bytes, [limit, cursor = std::move(cursor)](const DynamicsHttp& request) {
                return checked_page(request.page("/dynamics", limit, cursor));
            });
        }, identity_);
    }

    std::future<DynamicPost> create_dynamic(std::string content) override {
        return service_request([&] {
            check_string(content, kContentBytes);
            const auto bytes = content.capacity();
            return submit(bytes, [content = std::move(content)](const DynamicsHttp& request) {
                auto body = request.post("/dynamics", {{"content", content}});
                return post_item(std::move(body.at("item")));
            });
        }, identity_);
    }

    std::future<Json> list_comments(std::string dynamic_id, std::size_t limit, std::string cursor) override {
        return service_request([&] {
            check_string(dynamic_id, kIdentifierBytes);
            check_string(cursor, kIdentifierBytes);
            const auto bytes = dynamic_id.capacity() + cursor.capacity();
            return submit(bytes, [id = std::move(dynamic_id), limit,
                                  cursor = std::move(cursor)](const DynamicsHttp& request) {
                return checked_page(request.page(comments_path(id), limit, cursor));
            });
        }, identity_);
    }

    std::future<DynamicComment>
    create_comment(std::string dynamic_id, std::string content, std::string parent) override {
        return service_request([&] {
            check_string(dynamic_id, kIdentifierBytes);
            check_string(parent, kIdentifierBytes);
            check_string(content, kContentBytes);
            const auto bytes = dynamic_id.capacity() + content.capacity() + parent.capacity();
            return submit(bytes, [id = std::move(dynamic_id), content = std::move(content),
                                  parent = std::move(parent)](const DynamicsHttp& request) {
                Json body = {{"content", content}, {"parent_comment_id", parent.empty() ? Json(nullptr) : Json(parent)}};
                auto response = request.post(comments_path(id), std::move(body));
                return comment_item(std::move(response.at("item")));
            });
        }, identity_);
    }

    std::future<DynamicsUnreadStatus> get_unread() override {
        return service_request([&] {
            return submit(0, [](const DynamicsHttp& request) {
                const auto body = request.get("/dynamics/unread");
                DynamicsUnreadStatus status{body.value("has_unread", false), body.value("unread_count", std::int64_t{}),
                                            body.value("latest_id", std::string{})};
                check_string(status.latest_id, kIdentifierBytes);
                return status;
            });
        }, identity_);
    }

    std::future<void> mark_read(Json cursor) override {
        return service_request([&] {
            const auto bytes = json_bytes(cursor, 4096);
            return submit(bytes, [cursor = std::move(cursor)](const DynamicsHttp& request) mutable {
                request.post("/dynamics/read", cursor.is_object() ? std::move(cursor) : Json::object());
            });
        }, identity_);
    }

};
} // namespace agentluo::dynamics_detail
