/**
 * 仅供内核使用，识别同步事件回调栈，避免生命周期操作等待当前线程自身。
 */
#pragma once

namespace agentluo::detail {
bool event_callback_active() noexcept;
}
