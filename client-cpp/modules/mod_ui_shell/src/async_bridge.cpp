#include "ui_controller.hpp"
#include <agentluo/contracts/audio.hpp>
#include <agentluo/contracts/base.hpp>
#include <agentluo/contracts/live2d.hpp>
namespace agentluo::ui_shell {
using namespace std::chrono_literals;
// 返回的 future 可能比本模块及其服务句柄存活更久。与
// ServiceExecutor 一样，在 packaged_task 共享状态中保留 ResourceIdentity，
// 直到最后一个 future 销毁，取消的请求也不例外。
class Completion {
    struct Outcome {
        Json value_;
        std::exception_ptr error_;
    };
    std::shared_ptr<Outcome> outcome_ = std::make_shared<Outcome>();
    std::packaged_task<Json()> task_;
    std::mutex mutex_;
    bool done_{};

  public:
    explicit Completion(ResourceIdentity identity)
        : task_([identity = std::move(identity), outcome = outcome_] {
              ResourceScope scope(identity);
              if (outcome->error_)
                  std::rethrow_exception(outcome->error_);
              return std::move(outcome->value_);
          }) {
    }
    std::future<Json> get_future() {
        return task_.get_future();
    }
    bool done() {
        std::lock_guard lock(mutex_);
        return done_;
    }
    void set_value(Json value) {
        std::lock_guard lock(mutex_);
        if (done_)
            return;
        done_ = true;
        outcome_->value_ = std::move(value);
        task_();
    }
    void set_exception(std::exception_ptr error) {
        std::lock_guard lock(mutex_);
        if (done_)
            return;
        done_ = true;
        outcome_->error_ = std::move(error);
        task_();
    }
};
// Owns only an independent completion and weak callbacks, never the controller.
class ControlObserver final : public IKernelControlObserver {
  public:
    std::function<bool()> begin_;
    std::function<void(KernelControlResult)> complete_;
    bool started() override {
        return begin_();
    }
    void completed(KernelControlResult result) override {
        complete_(std::move(result));
    }
};
void UiShellController::execute_owner_job(const std::weak_ptr<UiShellController>& weak, const Job& job) {

    auto gui = weak.lock();
    if (!gui || gui->stopping_) {
        job.promise_->set_exception(std::make_exception_ptr(std::runtime_error("UI shell stopped")));
        return;
    }
    {
        // 已开始执行的所有者任务由真实执行结果完成；停止只取消尚未执行的任务。
        std::lock_guard lock(gui->queue_mutex_);
        std::erase_if(gui->posted_, [&](const auto& entry) {
            return entry.lock() == job.promise_;
        });
    }
    try {
        if (job.action_.starts_with("ui.") || job.action_.starts_with("settings.")) {
            gui->finish(job, gui->execute(job.action_, job.payload_));
            return;
        }
        gui->execute_owner_action(job);
    } catch (const std::exception& error) {
        if (gui)
            gui->fail(job, error.what());
        else
            job.promise_->set_exception(std::make_exception_ptr(std::runtime_error(error.what())));
    }
}
void UiShellController::submit_control(const std::shared_ptr<Job>& job) {
    auto control = require<IKernelControlService>();
    KernelControlAction action;
    KernelModuleRequest request;
    std::string old_id;
    if (job->action_ == "gui.unload") {
        action = KernelControlAction::UnloadUi;
    } else if (job->action_ == "module.swap_sync") {
        // Submission may come from any thread; the public snapshot is mutex protected.
        const auto current = snapshot();
        for (const auto& item : current.at("modules")) {
            const auto id = item.at("id").get<std::string>();
            if (id == "sync_sqlite" || id == "sync_memory")
                old_id = id;
        }
        if (old_id.empty())
            throw std::runtime_error("no sync provider loaded");
        request.id = old_id == "sync_sqlite" ? "sync_memory" : "sync_sqlite";
        action = KernelControlAction::SwapProvider;
    } else {
        request.id = job->payload_.at("id").get<std::string>();
        if (job->action_ == "module.load")
            action = KernelControlAction::Load;
        else if (job->action_ == "module.unload")
            action = KernelControlAction::Unload;
        else if (job->action_ == "module.reload")
            action = KernelControlAction::Reload;
        else
            throw std::invalid_argument("unknown module action");
        if (job->payload_.contains("config"))
            request.config = job->payload_.at("config");
        if (job->payload_.contains("path"))
            request.path = job->payload_.at("path").get<std::string>();
    }
    const auto weak = weak_from_this();
    auto observer = std::make_shared<ControlObserver>();
    observer->begin_ = [weak, job] {
        auto gui = weak.lock();
        if (!gui || gui->stopping_ || job->promise_->done())
            return false;
        std::lock_guard lock(gui->queue_mutex_);
        if (gui->stopping_)
            return false;
        std::erase_if(gui->posted_, [&](const auto& entry) {
            return entry.lock() == job->promise_;
        });
        return true;
    };
    observer->complete_ = [weak, job](KernelControlResult result) {
        if (!result.ok()) {
            if (auto gui = weak.lock())
                gui->fail(*job, result.detail);
            else
                job->promise_->set_exception(std::make_exception_ptr(std::runtime_error(result.detail)));
            return;
        }
        Json value = job->action_ == "gui.unload" ? Json{{"unloaded", true}} : Json{{"ok", true}};
        if (auto gui = weak.lock())
            gui->finish(*job, std::move(value));
        else
            job->promise_->set_value(std::move(value));
    };
    if (action == KernelControlAction::UnloadUi) {
        // Queue the restoration before the host request in this same owner batch.
        const auto code = dispatcher_->post([weak, job] {
            if (auto gui = weak.lock(); gui && !gui->stopping_) {
                try {
                    if (auto display = gui->services_.find<IDisplayHost>())
                        display->set_transparent(true);
                    else if (auto live = gui->services_.find<ILive2DService>())
                        live->set_transparent_background(true);
                } catch (...) {
                    gui->fail(*job, "display restoration failed");
                }
            }
        });
        if (code != OwnerDispatchCode::Accepted)
            throw std::runtime_error("owner dispatcher unavailable");
    }
    control->submit_observed(action, std::move(request), std::move(observer), std::move(old_id));
}
void UiShellController::finish(const Job& job, Json result) {
    update([&](Json& snapshot) {
        snapshot["completed"] = snapshot["completed"].get<int>() + 1;
        snapshot["last_action"] = job.action_;
        snapshot["last_error"] = "";
    });
    job.promise_->set_value(std::move(result));
}
void UiShellController::record_failure(Json& snapshot, const std::string& action, const std::string& error) {
    snapshot["failed"] = snapshot["failed"].get<std::uint64_t>() + 1;
    snapshot["last_action"] = action.substr(0, 256);
    snapshot["last_error"] = error.substr(0, 1024);
}
void UiShellController::fail(const Job& job, const std::string& error) {
    update([&](Json& snapshot) {
        record_failure(snapshot, job.action_, error);
    });
    if (job.bridge_)
        log(LogLevel::Warning, "ui_shell", "built-in action failed: " + job.action_.substr(0, 256));
    job.promise_->set_exception(std::make_exception_ptr(std::runtime_error(error)));
}
void UiShellController::collect_bridge_results() {
    if (bridge_actions_)
        bridge_actions_->collect();
}
void UiShellController::run() {
    ResourceScope scope(identity_);
    for (;;) {
        Job job;
        {
            std::unique_lock lock(queue_mutex_);
            wake_.wait(lock, [&] {
                return stopping_ || !queue_.empty();
            });
            if (stopping_)
                break;
            job = std::move(queue_.front());
            queue_.pop_front();
            update([&](Json& snapshot) {
                snapshot["pending"] = queue_.size();
                snapshot["busy"] = true;
            });
        }
        try {
            finish(job, execute(job.action_, job.payload_));
        } catch (const ProtocolError& error) {
            fail(job,
                 "HTTP " + std::to_string(error.status) + " " + error.code + " " +
                     error.body.dump(-1, ' ', false, Json::error_handler_t::replace).substr(0, 1024));
        } catch (const std::exception& error) {
            fail(job, error.what());
        } catch (...) {
            fail(job, "unknown action error");
        }
        update([](Json& snapshot) {
            snapshot["busy"] = false;
        });
    }
    // 仅停止本 shell 在仍为当前服务的实例上创建的录音。
    if (auto audio = services_.find<IAudioService>();
        audio && recording_id_ == reinterpret_cast<std::uintptr_t>(audio.get()) &&
        recording_generation_ == snapshot().value("audio_generation", std::uint64_t{})) {
        try {
            audio->stop_recording();
        } catch (...) {
        }
    }
    recording_id_ = 0;
    gated_action_.clear();
    gated_server_.clear();
    gated_args_ = Json{};
}
std::shared_ptr<ui_shell::builtin::UiAppBridge> UiShellController::make_bridge() {
    const auto weak_gui = weak_from_this();
    const std::weak_ptr<ui_shell::UiShellCore> weak_shell = shell_;
    auto bridge = std::make_shared<ui_shell::builtin::UiAppBridge>();
    bridge->snapshot = [weak_gui] {
        if (auto gui = weak_gui.lock())
            return gui->snapshot();
        return Json::object();
    };
    bridge->has_service = [weak_gui](const std::string& id) {
        if (auto gui = weak_gui.lock())
            return gui->services_.contains(id);
        return false;
    };
    bridge_actions_ = std::make_shared<ui_shell::UiActionBridge>(
        [weak_gui](const std::string& action, const Json& payload) {
            if (auto gui = weak_gui.lock())
                return gui->submit_action(action, payload, true);
            std::promise<Json> stopped;
            stopped.set_exception(std::make_exception_ptr(std::runtime_error("UI shell stopped")));
            return stopped.get_future();
        },
        [weak_gui](const std::string& action, const std::string& error) {
            if (auto gui = weak_gui.lock())
                gui->update([&](Json& snapshot) {
                    record_failure(snapshot, action, error);
                });
        });
    bridge->submit = [submissions = bridge_actions_](const std::string& action, const Json& payload) {
        submissions->submit(action, payload);
    };
    bridge->layout = [weak_shell] {
        if (auto snapshot = weak_shell.lock())
            return snapshot->export_layout_config();
        return Json::object();
    };
    bridge->plugins = [weak_shell] {
        if (auto snapshot = weak_shell.lock())
            return snapshot->list_plugins();
        return Json::array();
    };
    bridge->theme = [weak_shell] {
        if (auto snapshot = weak_shell.lock())
            return snapshot->current_theme();
        return std::string("light_tianyi");
    };

    return bridge;
}
std::future<Json> UiShellController::submit_action(std::string action, Json payload, bool bridge) {
    ResourceScope scope(identity_); // 外部/测试调用者也必须保持已投递 DSO 代码驻留
    auto promise = std::make_shared<Completion>(identity_);
    auto future = promise->get_future();
    std::shared_ptr<void> budget_ticket;
    try {
        budget_ticket = action_budget_.reserve(action, payload);
    } catch (const std::exception& error) {
        fail(Job{std::move(action), Json(), promise, {}, bridge}, error.what());
        return future;
    }
    Job job{std::move(action), std::move(payload), promise, std::move(budget_ticket), bridge};
    if (stopping_) {
        fail(job, "UI shell stopped");
        return future;
    }
    if (job.action_ == "gui.unload" || job.action_ == "gui.panel" || job.action_ == "display.transparent" ||
        job.action_.starts_with("ui.") || job.action_.starts_with("settings.") || job.action_.starts_with("module.") ||
        job.action_.starts_with("live2d.")) {
        {
            std::lock_guard lock(queue_mutex_);
            if (stopping_) {
                fail(job, "UI shell stopped");
                return future;
            }
            std::erase_if(posted_, [](const auto& iterator) {
                const auto completion = iterator.lock();
                return !completion || completion->done();
            });
            if (posted_.size() >= 32) {
                fail(job, "debug owner queue full");
                return future;
            }
            posted_.push_back(promise);
        }
        const auto weak = weak_from_this();
        const auto posted_job = std::make_shared<Job>(std::move(job));
        try {
            if (posted_job->action_ == "gui.unload" || posted_job->action_.starts_with("module.")) {
                submit_control(posted_job);
            } else if (dispatcher_->post([weak, posted_job] {
                           execute_owner_job(weak, *posted_job);
                       }) != OwnerDispatchCode::Accepted) {
                throw std::runtime_error("owner dispatcher unavailable");
            }
        } catch (const std::exception& error) {
            {
                std::lock_guard lock(queue_mutex_);
                std::erase_if(posted_, [&](const auto& entry) {
                    return entry.lock() == promise;
                });
            }
            fail(*posted_job, error.what());
        }
        return future;
    }
    {
        std::lock_guard lock(queue_mutex_);
        if (stopping_) {
            fail(job, "UI shell stopped");
            return future;
        }
        if (queue_.size() >= 32) {
            fail(job, "UI action queue full");
            return future;
        }
        queue_.push_back(std::move(job));
        update([&](Json& snapshot) {
            snapshot["pending"] = queue_.size();
        });
    }
    wake_.notify_one();
    return future;
}
void UiShellController::stop_jobs() {
    std::deque<Job> abandoned;
    std::vector<std::weak_ptr<Completion>> posted;
    {
        std::lock_guard lock(queue_mutex_);
        abandoned.swap(queue_);
        posted.swap(posted_);
    }
    for (const auto& job : abandoned)
        fail(job, "UI shell stopped");
    for (const auto& weak : posted)
        if (auto completion = weak.lock())
            completion->set_exception(std::make_exception_ptr(std::runtime_error("UI shell stopped")));
    wake_.notify_all();
    if (worker_.joinable())
        worker_.join(); // 等待线程退出时绝不持有状态/队列锁
    collect_bridge_results();
}
} // namespace agentluo::ui_shell
