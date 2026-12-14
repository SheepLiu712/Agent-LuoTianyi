#pragma once
#include "transfer_http.hpp"
#include <agentluo/contracts/sync.hpp>
#include <agentluo/support/async_result.hpp>
#include <agentluo/support/async_service.hpp>

namespace agentluo::data_transfer_detail {
class DataTransfer final : public IDataTransferService {
    ResourceIdentity identity_ = current_resource_identity();
    std::shared_ptr<IAuthService> auth_;
    std::shared_ptr<auth_session::State> session_;
    ServiceRegistry& services_;
    TransferHttp http_;
    ByteBudget imports_{kMaximumRetainedImportBytes};
    ServiceExecutor executor_;

    template <class Operation> auto submit(std::size_t bytes, Operation operation) {
        auto snapshot = auth_session::capture(*auth_, session_);
        return executor_.submit([snapshot = std::move(snapshot), operation = std::move(operation)]() mutable {
            // 任务结束即释放导入数据、额度和身份，future 仅持有结果。
            auto account = std::move(snapshot);
            auto current = std::move(operation);
            return current(account);
        }, bytes);
    }

    Json finish(const auth_session::Snapshot& snapshot, Json result, bool synchronize) {
        std::future<Json> sync;
        {
            auto lock = auth_session::guard(*auth_, session_, snapshot);
            if (synchronize) {
                if (auto service = services_.find<ISyncService>())
                    sync = service->synchronize();
            }
        }
        // 仅在屏障内启动同步，等待期间允许切换身份，返回前再次核验。
        if (sync.valid())
            sync.get();
        auto lock = auth_session::guard(*auth_, session_, snapshot);
        return result;
    }

  public:
    DataTransfer(std::shared_ptr<IAuthService> auth, ServiceRegistry& services, const Json& config)
        : auth_(std::move(auth)), session_(auth_session::find(services)), services_(services),
          http_(auth_, session_, config) {}

    void stop() {
        http_.cancel();
        executor_.stop();
    }

    std::future<void> export_data(std::string scope, std::string format, std::string path) override {
        return service_request([&] {
            check_scope(scope);
            check_export_format(format);
            check_path(path);
            const auto bytes = scope.capacity() + format.capacity() + path.capacity();
            return submit(bytes, [this, scope = std::move(scope), format = std::move(format),
                                  path = std::move(path)](const auth_session::Snapshot& snapshot) {
                const auto url = "/user/data/export?scope=" + http::encode(scope) + "&format=" + http::encode(format);
                http_.download(snapshot, url, path);
            });
        }, identity_);
    }

    std::future<ImportPreview> preview_import(std::string format, std::string scope, std::string character,
                                               std::vector<std::byte> bytes) override {
        try {
            const auto retained = preview_bytes(format, scope, character, bytes);
            auto lease = reserve_import(imports_, retained);
            return submit(retained, [this, lease = std::move(lease), format = std::move(format), scope = std::move(scope),
                                     character = std::move(character), bytes = std::move(bytes)](const auto& snapshot) {
                return http_.preview(snapshot, format, scope, character, bytes);
            });
        } catch (...) {
            return make_failed_future<ImportPreview>(std::current_exception(), identity_);
        }
    }

    std::future<Json> commit_import(std::string preview_id, std::string mode, bool confirm, bool extract) override {
        return service_request([&] {
            check_commit(preview_id, mode, confirm);
            const auto bytes = preview_id.capacity() + mode.capacity();
            return submit(bytes, [this, id = std::move(preview_id), mode = std::move(mode),
                                  confirm, extract](const auth_session::Snapshot& snapshot) {
                auto result = http_.post(snapshot, "/user/data/import/commit",
                                         {{"preview_id", id}, {"mode", mode}, {"confirm_replace", confirm},
                                          {"extract_memories", extract}});
                const bool committed = result.value("success", false) && result.value("committed", false);
                return finish(snapshot, std::move(result), committed);
            });
        }, identity_);
    }

    std::future<void> download_backup(std::string backup_id, std::string path) override {
        return service_request([&] {
            check_identifier(backup_id);
            check_path(path);
            const auto bytes = backup_id.capacity() + path.capacity();
            return submit(bytes, [this, id = std::move(backup_id), path = std::move(path)](const auto& snapshot) {
                http_.download(snapshot, "/user/data/backups/" + http::encode(id), path);
            });
        }, identity_);
    }

    std::future<Json> reset_user_data() override {
        return submit(0, [this](const auth_session::Snapshot& snapshot) {
            auto result = http_.post(snapshot, "/user/data/reset", {{"username", snapshot.tokens.user_id}});
            const bool ok = result.value("ok", false);
            return finish(snapshot, std::move(result), ok);
        });
    }
};
} // namespace agentluo::data_transfer_detail
