/**
 * 依赖 HTTP 客户端契约与标准库回调，提供带取消支持的二进制上传及流式响应处理。
 */
#pragma once
#include <stdexcept>
#include <string>
#include <utility>
#include <agentluo/support/http_client.hpp>
#include <atomic>
#include <functional>

namespace agentluo::http {
// 二进制上传与增量响应接收器。绝不能让异常越过 C 回调边界。
inline Response stream_request(const std::string& method,
                               const std::string& url,
                               std::string_view payload,
                               const std::string& content_type,
                               const std::string& token,
                               long timeout,
                               std::function<void(std::string_view)> sink = {},
                               const std::atomic<bool>* cancel = nullptr,
                               const std::string& ca_file = {},
                               ResponseLimits limits = {},
                               std::function<void(const Response&)> header_sink = {}) {
    // header_sink 只借用当前成功响应的头快照，不得保存引用；正文仍由 sink 分块接收。
    receive_detail::Context context;
    context.limits = limits;
    context.sink = std::move(sink);
    context.cancel = cancel;
    context.header_sink = std::move(header_sink);
    return receive_detail::perform(context, method, url, token, timeout, ca_file, content_type,
                                   payload, method != "GET", true);
}
}
