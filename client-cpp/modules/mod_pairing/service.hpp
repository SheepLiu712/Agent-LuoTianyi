#pragma once

#include "state.hpp"
#include <agentluo/contracts/pairing.hpp>
#include <agentluo/kernel/module.hpp>
#include <future>
#include <memory>
#include <stdexcept>
#include <string>
#include <utility>

namespace agentluo::pairing_detail {
class PairingService final : public IPairingService {
    std::shared_ptr<PairingState> state_;
    ResourceIdentity identity_ = current_resource_identity();

  public:
    explicit PairingService(std::shared_ptr<PairingState> state) : state_(std::move(state)) {
    }

    std::string url() const override {
        return status().at("url").get<std::string>();
    }

    std::string code() const override {
        return status().at("code").get<std::string>();
    }

    bool paired() const override {
        return status().at("paired").get<bool>();
    }

    Json status() const override {
        return state_->status();
    }

    std::future<Json> pair(std::string code, std::string session_token) override {
        // 同步执行本地操作，返回 future 的闭包持续持有本模块 DSO。
        std::packaged_task<Json()> task(
            [identity = identity_, state = state_, code = std::move(code), token = std::move(session_token)] {
                ResourceScope scope(identity);
                try {
                    return state->pair(code, token);
                } catch (const PairingError& error) {
                    throw std::runtime_error(error.what());
                }
            });
        auto future = task.get_future();
        task();
        return future;
    }
};

} // namespace agentluo::pairing_detail
