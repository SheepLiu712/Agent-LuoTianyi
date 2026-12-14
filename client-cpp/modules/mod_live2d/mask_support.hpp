/**
 * 依赖标准跨度；遍历实际遮罩网格，供渲染和无图形环境的调用计数测试共用。
 */
#pragma once
#include <cstddef>
#include <span>

namespace agentluo::live2d_detail {
inline std::span<const int> mask_drawables(const int* masks, int mask_count) {
    if (!masks || mask_count <= 0)
        return {};
    return {masks, static_cast<std::size_t>(mask_count)};
}
} // 命名空间 agentluo::live2d_detail
