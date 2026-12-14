#include "ui_controller.hpp"
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/audio.hpp>
#include <agentluo/contracts/audio_replay.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/base.hpp>
#include <agentluo/contracts/call.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/client_llm.hpp>
#include <agentluo/contracts/data_transfer.hpp>
#include <agentluo/contracts/device_health.hpp>
#include <agentluo/contracts/display.hpp>
#include <agentluo/contracts/dynamics.hpp>
#include <agentluo/contracts/json.hpp>
#include <agentluo/contracts/live2d.hpp>
#include <agentluo/contracts/local_ux.hpp>
#include <agentluo/contracts/message.hpp>
#include <agentluo/contracts/pairing.hpp>
#include <agentluo/contracts/render_overlay.hpp>
#include <agentluo/contracts/sync.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/kernel/kernel_events.hpp>
#include <algorithm>
#include <array>
#include <atomic>
#include <cctype>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstring>
#include <deque>
#include <filesystem>
#include <fstream>
namespace agentluo::ui_shell {
using namespace std::chrono_literals;
std::string local_message_id() {
    static std::atomic<std::uint64_t> sequence{};
    const auto stamp = std::chrono::system_clock::now().time_since_epoch().count();
    return "gui-" + std::to_string(stamp) + "-" + std::to_string(++sequence);
}
std::vector<std::byte> test_voice() {
    std::vector<std::byte> pcm_bytes(16000 * 2);
    for (std::size_t i = 0; i < 16000; ++i) {
        const auto value = static_cast<std::int16_t>(std::sin(i * 2.0 * 3.141592653589793 * 440 / 16000) * 6000);
        pcm_bytes[i * 2] = std::byte(static_cast<unsigned>(value) & 255);
        pcm_bytes[i * 2 + 1] = std::byte((static_cast<unsigned>(value) >> 8) & 255);
    }
    return pcm_bytes;
}
void UiShellController::execute_owner_action(const Job& job) {
    if (job.action_ == "gui.panel") {
        const auto name = job.payload_.at("name").get<std::string>();
        update([&](Json& snapshot) {
            if (!snapshot["panels"].contains(name))
                throw std::invalid_argument("unknown panel");
            snapshot["panels"][name] = job.payload_.at("expanded").get<bool>();
        });
    } else if (job.action_ == "live2d.expression")
        require<ILive2DService>()->set_expression(job.payload_.at("name").get<std::string>());
    else if (job.action_ == "live2d.transparent")
        require<ILive2DService>()->set_transparent_background(job.payload_.at("value").get<bool>());
    else if (job.action_ == "display.transparent") {
        if (auto display = services_.find<IDisplayHost>())
            display->set_transparent(job.payload_.at("value").get<bool>());
        else
            require<ILive2DService>()->set_transparent_background(job.payload_.at("value").get<bool>());
    } else
        throw std::invalid_argument("unknown owner action");
    finish(job, {{"ok", true}});
}
Json UiShellController::accept_agreement(const std::shared_ptr<IAuthService>& auth) {

    if (gated_action_.empty())
        throw std::runtime_error("no agreement pending");
    if (auth->server_url() != gated_server_)
        throw std::runtime_error("auth server changed; log in again before accepting");
    const auto retry = gated_action_;
    auto original = gated_args_;
    if (retry == "auth.register") {
        original["accepted"] = true;
        original["agreement_version"] = agreement_.version;
    } else {
        Json credential;
        if (retry == "auth.auto_login" && !original.value("login_token", std::string{}).empty())
            credential = {{"kind", "auto_login"},
                          {"username", original.value("username", "")},
                          {"token", original["login_token"]}};
        else {
            if (original.value("password", std::string{}).empty())
                throw std::runtime_error("agreement needs a password: enter credentials and log in again");
            credential = {
                {"kind", "password"}, {"username", original.value("username", "")}, {"password", original["password"]}};
        }
        try {
            await(auth->accept_agreement(
                {{"accepted", true}, {"agreement_version", agreement_.version}, {"credential", credential}}));
        } catch (const ProtocolError& error) {
            if (error.code != "AGREEMENT_CHANGED" && !(error.status == 403 && error.code == "AGREEMENT_REQUIRED"))
                throw;
            agreement_ = await(auth->agreement());
            update([&](Json& snapshot) {
                snapshot["agreement"] = {{"version", agreement_.version}, {"content", agreement_.content}};
            });
            return {{"agreement_required", true}, {"version", agreement_.version}};
        }
    }
    return auth_action(retry, std::move(original));
}
Json UiShellController::request_auth(const std::shared_ptr<IAuthService>& auth,
                                     const std::string& action,
                                     Json& payload) {
    Json result;
    if (action == "auth.login") {
        const auto tokens = await(auth->login(payload.value("server_url", auth->server_url()),
                                              payload.value("username", ""),
                                              payload.value("password", "")));
        result = {{"user_id", tokens.user_id}};
    } else if (action == "auth.auto_login") {
        if (auto tokens = auth->tokens()) {
            payload["username"] = tokens->user_id;
            payload["login_token"] = tokens->login_token;
        }
        const auto tokens =
            payload.value("login_token", std::string{}).empty()
                ? await(auth->refresh_message_token())
                : await(auth->auto_login(payload.value("username", ""), payload["login_token"].get<std::string>()));
        result = {{"user_id", tokens.user_id}};
    } else if (action == "auth.register") {
        if (payload.contains("server_url") && payload["server_url"] != auth->server_url())
            throw std::runtime_error("registration uses auth server; apply URL with Login first");
        result = await(auth->register_account({{"username", payload.value("username", "")},
                                               {"password", payload.value("password", "")},
                                               {"invite_code", payload.value("invite_code", "")},
                                               {"agreement_version", payload.value("agreement_version", "")},
                                               {"accepted", payload.value("accepted", false)}}));
    } else if (action == "auth.reset") {
        if (payload.contains("server_url") && payload["server_url"] != auth->server_url())
            throw std::runtime_error("password reset uses auth server; apply URL with Login first");
        result = await(auth->reset_account({{"invite_code", payload.value("invite_code", "")},
                                            {"new_username", payload.value("username", "")},
                                            {"new_password", payload.value("password", "")}}));
    } else
        throw std::invalid_argument("unknown auth action");

    return result;
}
Json UiShellController::auth_action(const std::string& action, Json payload) {
    auto auth = require<IAuthService>();
    if (action == "auth.accept") {
        return accept_agreement(auth);
    }
    try {
        auto result = request_auth(auth, action, payload);
        gated_action_.clear();
        gated_args_ = Json{};
        update([&](Json& snapshot) {
            snapshot["agreement_required"] = false;
            snapshot["auth_result"] = result;
        });
        shell_->set_plugin_visible("builtin.auth", false);
        return result;
    } catch (const ProtocolError& error) {
        if ((error.status == 403 && error.code == "AGREEMENT_REQUIRED") || error.code == "AGREEMENT_CHANGED") {
            // 仅在文档成功获取后才提交对应门控状态。
            auto document = await(auth->agreement());
            gated_action_ = action;
            gated_args_ = payload;
            gated_server_ = auth->server_url();
            agreement_ = std::move(document);
            update([&](Json& snapshot) {
                snapshot["agreement_required"] = true;
                snapshot["agreement"] = {{"version", agreement_.version}, {"content", agreement_.content}};
            });
            shell_->set_plugin_visible("builtin.auth", true);
            return {{"agreement_required", true}, {"version", agreement_.version}};
        }
        throw;
    }
}
Json UiShellController::pairing_action(const std::string& action, const Json& payload) {
    auto pairing = require<IPairingService>();
    if (action == "pairing.status")
        return pairing->status();
    if (action == "pairing.pair") {
        if (!payload.is_object() || !payload.contains("code") || !payload["code"].is_string() ||
            (payload.contains("token") && !payload["token"].is_string()))
            throw std::invalid_argument("pairing requires string code and optional string token");
        return await(pairing->pair(payload["code"].get<std::string>(), payload.value("token", std::string{})));
    }
    throw std::invalid_argument("unknown pairing action");
}
void UiShellController::prepare_local_message(ChatMessageItem& local,
                                              const std::string& retry,
                                              const std::string& text) {
    update([&](Json&) {
        if (!retry.empty()) {
            local.client_msg_id = state_->chat_.retry(retry, text);
            local.uuid = retry;
        } else
            state_->chat_.merge(local);
        state_->sending_thread_ = std::this_thread::get_id();
        state_->sending_uuid_ = local.uuid;
        state_->sending_client_id_ = local.client_msg_id;
    });
}
void UiShellController::unbind_local_message(ChatMessageItem& local) {

    update([&](Json&) {
        local.client_msg_id = state_->sending_client_id_;
        state_->sending_uuid_.clear();
        state_->sending_client_id_.clear();
        state_->sending_thread_ = {};
    });
}
void UiShellController::complete_local_message(const ChatMessageItem& local,
                                               const std::string& status,
                                               const std::string& error) {
    update([&](Json&) {
        state_->chat_.complete(local.client_msg_id, status, error);
    });
}
template <class Callback>
Json UiShellController::send_chat(const std::string& type,
                                  const std::string& text,
                                  const std::string& retry,
                                  Callback callback) {
    ChatMessageItem local;
    local.uuid = local.client_msg_id = local_message_id();
    local.role = "user";
    local.type = type;
    local.text = text;
    local.timestamp = std::chrono::duration<double>(std::chrono::system_clock::now().time_since_epoch()).count();
    local.delivery_state = "sending";
    prepare_local_message(local, retry, text);
    const auto unbind = [&] {
        unbind_local_message(local);
    };
    const auto complete = [&](const std::string& status, const std::string& error = {}) {
        complete_local_message(local, status, error);
    };

    try {
        auto future = callback(local.client_msg_id);
        unbind();
        auto result = await(std::move(future));
        if (result.is_object() && ((result.contains("ok") && result["ok"] == false) ||
                                   (result.contains("success") && result["success"] == false)))
            throw std::runtime_error("message send rejected");
        complete("sent");
        return result;
    } catch (const ProtocolError& error) {
        if (!state_->sending_uuid_.empty())
            unbind();
        complete("failed", "message send rejected (HTTP " + std::to_string(error.status) + ")");
        throw;
    } catch (const std::exception& error) {
        if (!state_->sending_uuid_.empty())
            unbind();
        complete("failed", error.what());
        throw;
    } catch (...) {
        if (!state_->sending_uuid_.empty())
            unbind();
        complete("failed", "unknown message send error");
        throw;
    }
}
Json UiShellController::send_image(const Json& payload) {

    return send_chat("image", "", {}, [&](const auto&) {
        auto chat = require<IChatService>();
        const std::filesystem::path path = payload.at("path").get<std::string>();
        auto extension = path.extension().string();
        std::transform(extension.begin(), extension.end(), extension.begin(), [](unsigned char character) {
            return static_cast<char>(std::tolower(character));
        });
        const std::map<std::string, std::string> mime_types{{".png", "image/png"},
                                                            {".jpg", "image/jpeg"},
                                                            {".jpeg", "image/jpeg"},
                                                            {".gif", "image/gif"},
                                                            {".webp", "image/webp"}};
        if (!mime_types.contains(extension))
            throw std::invalid_argument("supported images: png, jpg, jpeg, gif, webp");
        std::ifstream input(path, std::ios::binary | std::ios::ate);
        if (!input)
            throw std::runtime_error("cannot open image");
        const auto size = input.tellg();
        if (size <= 0 || size > 6 * 1024 * 1024)
            throw std::length_error("image must be 1 byte..6 MiB");
        std::vector<std::byte> bytes(static_cast<std::size_t>(size));
        input.seekg(0);
        if (!input.read(reinterpret_cast<char*>(bytes.data()), static_cast<std::streamsize>(bytes.size())))
            throw std::runtime_error("cannot read image");
        return chat->send_image(std::move(bytes), mime_types.at(extension));
    });
}
Json UiShellController::chat_send_action(const std::string& action, const Json& payload) {
    if (action == "chat.send_text") {
        const auto text = payload.value("text", std::string{});
        return send_chat("text", text, payload.value("retry_of", std::string{}), [&](const auto& id) {
            return require<IChatService>()->send_text(text, id);
        });
    }
    if (action == "chat.send_image") {
        return send_image(payload);
    }
    if (action == "chat.send_recording") {
        return send_chat("voice", "", {}, [&](const auto&) {
            auto audio = require<IAudioService>();
            if (recording_id_ != reinterpret_cast<std::uintptr_t>(audio.get()) ||
                recording_generation_ != snapshot().value("audio_generation", std::uint64_t{})) {
                recording_id_ = 0;
                update([](Json& snapshot) {
                    snapshot["recording"] = false;
                });
                throw std::runtime_error("recording audio was unloaded or replaced");
            }
            auto pcm_bytes = audio->stop_recording();
            recording_id_ = 0;
            update([](Json& snapshot) {
                snapshot["recording"] = false;
            });
            auto chat = require<IChatService>();
            return chat->send_voice_pcm(std::move(pcm_bytes), 16000);
        });
    }
    if (action == "chat.test_voice" || action == "call.inject_voice") {
        auto audio = require<IAudioService>();
        if (audio->backend() != "virtual")
            throw std::runtime_error("test voice requires virtual audio");
        auto pcm_bytes = test_voice();
        if (action == "call.inject_voice") {
            auto call = require<ICallService>();
            if (call->state().status != CallState::Active)
                throw std::runtime_error("call is not active");
            audio->inject_input_pcm(pcm_bytes, 16000);
            return {{"injected_bytes", pcm_bytes.size()}};
        }
        auto chat = require<IChatService>();
        return await(chat->send_voice_pcm(std::move(pcm_bytes), 16000));
    }
    throw std::invalid_argument("unknown chat send action");
}
Json UiShellController::ui_action(const std::string& action, const Json& payload) {
    const auto plugin_id = [&] {
        return payload.at("plugin_id").get<std::string>();
    };

    auto& shell = *shell_;
    if (action == "ui.plugin_action") {
        if (!payload.empty()) {
            const auto name = payload.at("action_id").get<std::string>();
            shell.dispatch_plugin_action(plugin_id(), name, payload.value("payload", Json::object()));
        }
        std::lock_guard lock(state_->mutex_);
        return state_->value_.value("last_plugin_action", Json::object());
    }
    if (action == "ui.list_plugins")
        return shell.list_plugins();
    if (action == "ui.export_layout") {
        auto value = shell.export_layout_config();
        update([&](Json& snapshot) {
            snapshot["layout_export"] = value;
        });
        return value;
    }
    if (action == "ui.set_visible")
        shell.set_plugin_visible(plugin_id(), payload.at("visible").get<bool>());
    else if (action == "ui.set_order")
        shell.set_plugin_order(plugin_id(), payload.at("order").get<int>());
    else if (action == "ui.set_slot")
        shell.set_plugin_slot(plugin_id(), payload.at("slot").get<UiSlot>());
    else if (action == "ui.set_layout")
        shell.apply_layout_config(payload);
    else if (action == "ui.save_layout")
        shell.save_layout_config();
    else if (action == "ui.apply_preset")
        shell.apply_layout_preset(payload.at("preset").get<std::string>());
    else if (action == "ui.set_theme")
        shell.set_theme(payload.at("theme").get<std::string>());
    else if (action == "ui.open_drawer")
        shell.open_drawer(plugin_id());
    else if (action == "ui.close_drawer")
        shell.close_drawer();
    else if (action == "ui.register_json_plugin") {
        const bool loaded = payload.contains("path")
                                ? shell.load_declarative_plugin_file(payload.at("path").get<std::string>())
                                : shell.load_declarative_plugin_json(payload.at("manifest"));
        if (!loaded)
            throw std::invalid_argument("invalid declarative UI plugin");
    } else
        throw std::invalid_argument("unknown UI action");
    return {{"ok", true}};
}
Json UiShellController::cache_action(const std::string& action, const Json& payload) {
    auto sync = services_.find<ISyncService>();
    auto local_ux = services_.find<ILocalUxService>();
    if (!sync && !local_ux)
        throw std::runtime_error("cache backend not loaded");
    if (action == "cache.quota") {
        const auto quota_mib = payload.at("mib").is_string() ? std::stoull(payload.at("mib").get<std::string>())
                                                             : payload.at("mib").get<std::uint64_t>();
        await(local_ux ? local_ux->set_cache_quota_mib(quota_mib) : sync->set_cache_quota_mib(quota_mib));
    } else if (action == "cache.prune")
        await(local_ux ? local_ux->prune_cache(payload.value("scope", "all"))
                       : sync->prune_cache(payload.value("scope", "all")));
    else if (action != "cache.stats")
        throw std::invalid_argument("unknown cache action");
    const auto stats = await(local_ux ? local_ux->cache_stats() : sync->cache_stats());
    Json result{{"total_bytes", stats.total_bytes},
                {"quota_mib", stats.quota_mib},
                {"assistant_tts_bytes", stats.assistant_tts.bytes},
                {"assistant_tts_protected", true}};
    update([&](Json& snapshot) {
        snapshot["cache"] = result;
    });
    return result;
}
Json UiShellController::data_action(const std::string& action, const Json& payload) {
    auto transfer = require<IDataTransferService>();
    auto path = payload.value("path", std::string{});
    if (!path.empty() && std::filesystem::path(path).is_relative()) {
        if (paths_.data_dir.empty())
            throw std::runtime_error("data_dir required for relative transfer paths");
        path = (std::filesystem::path(paths_.data_dir) / path).string();
    }
    if (action == "data.export")
        await(transfer->export_data(payload.value("scope", "all"), payload.value("format", "zip"), path));
    else if (action == "data.preview") {
        const auto format = payload.value("format", std::string("auto"));
        const auto import_scope = payload.value("scope", std::string("all"));
        const auto character_id = payload.value("character_id", std::string("luotianyi"));
        if (format.size() > 32 || import_scope.size() > 16 || character_id.size() > 256)
            throw std::length_error("GUI import parameters exceed byte budget");
        if (!std::filesystem::is_regular_file(path))
            throw std::runtime_error("import path must be a regular file");
        std::ifstream input(path, std::ios::binary | std::ios::ate);
        if (!input)
            throw std::runtime_error("cannot open import file");
        const auto size = input.tellg();
        if (size <= 0 || size > static_cast<std::streamoff>(ui_shell::kMaxUiImportBytes))
            throw std::length_error("GUI import file must be 1 byte..1 MiB");
        std::vector<std::byte> bytes(static_cast<std::size_t>(size));
        input.seekg(0);
        if (!input.read(reinterpret_cast<char*>(bytes.data()), static_cast<std::streamsize>(bytes.size())))
            throw std::runtime_error("cannot read import file");
        if (input.peek() != std::char_traits<char>::eof())
            throw std::length_error("import file grew during read");
        auto preview = await(transfer->preview_import(format, import_scope, character_id, std::move(bytes)));
        Json result{{"preview_id", preview.preview_id}, {"counts", preview.counts}, {"warnings", preview.warnings}};
        update([&](Json& snapshot) {
            snapshot["import_preview"] = result;
        });
        return result;
    } else if (action == "data.commit")
        return await(transfer->commit_import(payload.at("preview_id").get<std::string>(), "merge", false, false));
    else
        throw std::invalid_argument("unknown data action");
    return {{"ok", true}};
}
Json UiShellController::call_action(const std::string& action, const Json& payload) {
    auto call = require<ICallService>();
    if (action == "call.mute" || action == "call.barge_in") {
        events_.publish(CallControlEvent{action == "call.mute" ? "mute" : "barge_in", payload.value("value", false)});
        return {{"queued", true}};
    }
    if (action == "call.capability") {
        auto result = await(call->check_capability(payload.value("character_id", "luotianyi")));
        update([&](Json& snapshot) {
            snapshot["capability"] = result;
        });
        return result;
    }
    if (action == "call.start")
        call->start_call(payload.value("character_id", "luotianyi"));
    else if (action == "call.hangup")
        call->hangup();
    else
        throw std::invalid_argument("unknown call action");
    return {{"queued", true}};
}
Json UiShellController::dynamics_action(const std::string& action, const Json& payload) {
    auto dynamics = require<IDynamicsService>();
    if (action == "dynamics.list" || action == "dynamics.comments") {
        auto page =
            action == "dynamics.list"
                ? await(dynamics->list_dynamics(20, payload.value("cursor", "")))
                : await(dynamics->list_comments(payload.at("id").get<std::string>(), 20, payload.value("cursor", "")));
        update([&](Json& snapshot) {
            snapshot[action == "dynamics.list" ? "dynamics" : "comments"] = page;
            if (action == "dynamics.comments")
                snapshot["comments_id"] = payload.at("id");
        });
        return page;
    }
    if (action == "dynamics.post") {
        const auto iterator = await(dynamics->create_dynamic(payload.value("content", "")));
        return {{"id", iterator.id}, {"content", iterator.content}};
    }
    if (action == "dynamics.reply") {
        const auto character = await(dynamics->create_comment(
            payload.at("id").get<std::string>(), payload.value("content", ""), payload.value("parent_id", "")));
        return {{"id", character.id}, {"content", character.content}};
    }
    if (action == "dynamics.read")
        await(dynamics->mark_read());
    else if (action != "dynamics.unread")
        throw std::invalid_argument("unknown dynamics action");
    const auto unread = await(dynamics->get_unread());
    update([&](Json& snapshot) {
        snapshot["unread"] = unread.has_unread;
        snapshot["unread_count"] = unread.unread_count;
    });
    return {{"has_unread", unread.has_unread}, {"unread_count", unread.unread_count}};
}
Json UiShellController::history_action(const Json& payload) {
    auto sync = require<ISyncService>();
    HistoryPage page;
    const bool offline = payload.value("local_only", false);
    if (!offline) {
        await(sync->synchronize());
        std::optional<std::int64_t> through;
        if (payload.contains("through_index"))
            through = payload.at("through_index").get<std::int64_t>();
        page = await(sync->fetch_page(through, 50));
    } else {
        // 本地历史由显式 GUI 动作选择；远端认证和协议错误绝不被回退吞掉。
        const auto through = payload.value("through_index", std::numeric_limits<std::int64_t>::max());
        if (through < 0)
            throw std::invalid_argument("negative through_index");
        const auto before = through == std::numeric_limits<std::int64_t>::max() ? 0 : through + 1;
        page.items = await(sync->cached_history(before, 51));
        std::sort(page.items.begin(), page.items.end(), [](const auto& left, const auto& right) {
            return left.chat_index < right.chat_index;
        });
        page.has_more = page.items.size() > 50;
        if (page.has_more)
            page.items.erase(page.items.begin());
        page.covered_range = {{"through_index", through}, {"complete", false}};
    }
    if (page.items.size() > 50)
        throw std::length_error("GUI history page exceeds message budget");
    for (const auto& item : page.items)
        ui_shell::ChatWindow::validate(item);
    std::sort(page.items.begin(), page.items.end(), [](const auto& left, const auto& right) {
        return left.chat_index < right.chat_index;
    });
    (void)ui_shell::json_memory_cost(page.covered_range, 4096);
    Json result;
    update([&](Json& snapshot) {
        const auto first = state_->chat_.first_committed();
        const bool older = payload.contains("through_index") && !page.items.empty() && first > 0 &&
                           page.items.front().chat_index < first;
        Json cursors = Json::array();
        for (const auto& item : page.items)
            cursors.push_back({{"index", item.chat_index}});
        // 反向合并旧页，逐条释放提供方正文；窗口只保留请求方向上的有界部分。
        for (std::size_t n = 0; n < page.items.size(); ++n) {
            const auto index = older ? page.items.size() - n - 1 : n;
            state_->chat_.merge(page.items[index], older);
            page.items[index] = ChatMessageItem{};
        }
        Json history{{"items", std::move(cursors)},
                     {"has_more", page.has_more},
                     {"covered_range", std::move(page.covered_range)},
                     {"offline", offline}};
        (void)ui_shell::json_memory_cost(history, ui_shell::ChatWindow::kHistoryBytes);
        snapshot["history"] = std::move(history);
        result = snapshot["history"];
    });
    return result;
}
Json UiShellController::replay_action(const std::string& action) {
    auto replay = require<IAudioReplayService>();
    if (action == "replay.pause")
        replay->pause();
    else if (action == "replay.resume")
        replay->resume();
    else if (action == "replay.stop")
        replay->stop();
    else
        throw std::invalid_argument("unknown replay action");
    return {{"ok", true}};
}
Json UiShellController::quick_prompts_action() {

    auto local_ux = require<ILocalUxService>();
    const auto prompts = await(local_ux->list_quick_prompts());
    update([&](Json& snapshot) {
        snapshot["quick_prompts"] = prompts;
    });
    return prompts;
}
Json UiShellController::play_message_action(const std::string& action, const Json& payload) {

    auto replay = require<IAudioReplayService>();
    await(replay->play_message_audio(payload.at("uuid").get<std::string>(),
                                     action == "chat.play_tts" ? "assistant_tts" : "user_audio"));
    return {{"ok", true}};
}
Json UiShellController::configure_client_llm(const Json& payload) {

    auto client_llm = require<IClientLlmService>();
    client_llm->configure_provider(payload.at("type_id").get<std::string>(),
                                   {payload.value("base_url", ""),
                                    payload.value("api_key", ""),
                                    payload.value("model", ""),
                                    payload.value("stream", true)});
    return {{"ok", true}};
}
Json UiShellController::record_audio_action() {

    auto audio = require<IAudioService>();
    if (recording_id_ && recording_generation_ == snapshot().value("audio_generation", std::uint64_t{}))
        throw std::runtime_error("debug recording already active");
    audio->start_recording(16000);
    recording_id_ = reinterpret_cast<std::uintptr_t>(audio.get());
    recording_generation_ = snapshot().value("audio_generation", std::uint64_t{});
    update([](Json& snapshot) {
        snapshot["recording"] = true;
    });
    return {{"recording", true}};
}
Json UiShellController::settings_action(const std::string& action, const Json& payload) {
    if (action == "settings.auto_theme") {
        shell_->apply_layout_config({{"auto_theme_from_light_sensor", payload.at("value")}});
        return {{"ok", true}};
    }
    if (action == "settings.light_threshold") {
        shell_->apply_layout_config(
            {{"light_sensor_dark_threshold_lux", std::stod(payload.at("lux").get<std::string>())}});
        return {{"ok", true}};
    }
    if (action == "settings.layout_field") {
        shell_->apply_layout_config({{"layout", {{payload.at("key").get<std::string>(), payload.at("value")}}}});
        return {{"ok", true}};
    }

    throw std::invalid_argument("unknown UI action: " + action);
}
Json UiShellController::execute(const std::string& action, const Json& payload) {

    if (action.starts_with("ui.")) {
        return ui_action(action, payload);
    }
    if (action.starts_with("settings."))
        return settings_action(action, payload);
    if (action == "sensors.switch") {
        if (!services_.contains(ILocalIpcService::kServiceId))
            throw std::runtime_error("local IPC not loaded");
        events_.publish(UiPluginActionEvent{"builtin.sensors", "gateway.set", payload});
        return {{"queued", true}}; // 设备状态仅在收到网关 SensorEvent 时改变。
    }
    if (action == "chat.prompts") {
        return quick_prompts_action();
    }
    if (action == "chat.play_tts" || action == "chat.play_voice") {
        return play_message_action(action, payload);
    }
    if (action.starts_with("replay.")) {
        return replay_action(action);
    }
    if (action.starts_with("cache.")) {
        return cache_action(action, payload);
    }
    if (action == "client_llm.configure") {
        return configure_client_llm(payload);
    }
    if (action.starts_with("data.")) {
        return data_action(action, payload);
    }
    if (action.starts_with("pairing."))
        return pairing_action(action, payload);
    if (action.starts_with("auth."))
        return auth_action(action, payload);
    if (action == "chat.history") {
        return history_action(payload);
    }
    if (action == "chat.connect") {
        auto chat = require<IChatService>();
        chat->connect();
        return {{"queued", true}};
    }
    if (action == "chat.send_text" || action == "chat.send_image" || action == "chat.send_recording" ||
        action == "chat.test_voice" || action == "call.inject_voice")
        return chat_send_action(action, payload);
    if (action == "audio.record") {
        return record_audio_action();
    }
    if (action.starts_with("call.")) {
        return call_action(action, payload);
    }
    if (action.starts_with("dynamics.")) {
        return dynamics_action(action, payload);
    }
    throw std::invalid_argument("unknown UI action: " + action);
}
} // namespace agentluo::ui_shell
