/**
 * 依赖模块私有 SSE 解码器及内核 JSON 契约，聚合提供方响应并转发增量、用量与完成消息。
 */
#pragma once

#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <functional>
#include <stdexcept>
#include <string>
#include <utility>
#include "sse_decoder.hpp"
#include <atomic>

namespace agentluo::client_llm_detail {
class ResponseForwarder {
    static constexpr std::size_t kResponseLimitBytes = 8 * 1024 * 1024;
    const std::string& request_id_;
    const Json& payload_;
    const std::atomic<bool>& cancelled_;
    bool provider_stream_;
    std::function<void(const Json&)> respond_;
    std::string plain_;
    std::string content_;
    Json usage_ = Json::object();
    std::size_t sequence_{};
    bool ended_{};
    bool saw_finish_{};
    SseDecoder decoder_;

    void check_cancelled() const {
        if (cancelled_)
            throw std::runtime_error("request cancelled");
    }

    void emit(const Json& delta) {
        check_cancelled();
        std::string text;
        if (delta.is_string())
            text = delta.get<std::string>();
        else if (delta.is_object() && delta.contains("content") && delta.at("content").is_string())
            text = delta.at("content").get<std::string>();
        if (text.empty())
            return;
        if (content_.size() + text.size() > kResponseLimitBytes)
            throw std::length_error("LLM content limit");
        content_ += text;
        if (payload_.value("stream", false))
            respond_({{"request_id", request_id_}, {"sequence", sequence_++}, {"delta", text}, {"done", false}});
    }

    void consume_event(std::string_view event) {
        if (ended_)
            throw std::runtime_error("SSE data after DONE");
        if (event == "[DONE]") {
            ended_ = true;
            return;
        }
        auto chunk = Json::parse(event);
        if (chunk.contains("error"))
            throw std::runtime_error("provider returned an SSE error");
        if (chunk.contains("usage") && !chunk.at("usage").is_null())
            usage_ = chunk.at("usage");
        if (chunk.contains("choices") && !chunk.at("choices").empty()) {
            const auto& choice = chunk.at("choices").at(0);
            if (choice.contains("delta"))
                emit(choice.at("delta"));
            if (choice.contains("finish_reason") && !choice.at("finish_reason").is_null())
                saw_finish_ = true;
        }
    }

    void finish_provider() {
        if (provider_stream_) {
            decoder_.finish();
            if (!ended_ && !saw_finish_)
                throw std::runtime_error("truncated SSE completion");
        } else {
            auto body = Json::parse(plain_);
            if (body.contains("error"))
                throw std::runtime_error("provider returned an error");
            emit(body.at("choices").at(0).at("message"));
            usage_ = body.value("usage", Json::object());
        }
    }

  public:
    ResponseForwarder(const std::string& request_id,
                      const Json& payload,
                      const std::atomic<bool>& cancelled,
                      bool provider_stream,
                      std::function<void(const Json&)> respond)
        : request_id_(request_id), payload_(payload), cancelled_(cancelled), provider_stream_(provider_stream),
          respond_(std::move(respond)), decoder_([this](auto event) {
              consume_event(event);
          }) {
    }

    // 解码器回调捕获自身地址，禁止复制或移动以免回调引用失效。
    ResponseForwarder(const ResponseForwarder&) = delete;
    ResponseForwarder& operator=(const ResponseForwarder&) = delete;

    void feed(std::string_view bytes) {
        check_cancelled();
        if (provider_stream_) {
            decoder_.feed(bytes);
        } else {
            if (plain_.size() + bytes.size() > kResponseLimitBytes)
                throw std::length_error("LLM response limit");
            plain_.append(bytes);
        }
    }

    void finish() {
        check_cancelled();
        finish_provider();
        if (payload_.value("use_json", false) && Json::parse(content_, nullptr, false).is_discarded())
            throw std::runtime_error("invalid JSON model content");
        respond_({{"request_id", request_id_},
                  {"sequence", sequence_},
                  {"content", content_},
                  {"usage", usage_},
                  {"done", true}});
    }
};
} // 命名空间 agentluo::client_llm_detail
