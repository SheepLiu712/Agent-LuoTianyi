/**
 * 依赖：显示服务、GLES 与可选 Cubism Core；功能：模型渲染与命中区域，维持 Stub 降级和释放语义。
 */
#pragma once
#include "asset_budget.hpp"
#include "hit_tester.hpp"
#include "texture_budget.hpp"
#include <agentluo/contracts/display.hpp>
#include <agentluo/contracts/json.hpp>
#include <agentluo/contracts/live2d.hpp>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace agentluo::live2d_detail {
struct Frame {
    Live2DStatus state;
    double elapsed_seconds{}, delta_seconds{};
    int width{}, height{};
    std::uint64_t expression_revision{}, motion_revision{};
    StageBoundsEvent stage;
};
class ILive2DRenderer {
  public:
    virtual ~ILive2DRenderer() = default;
    virtual const char* backend() const = 0;
    virtual void draw(const Frame&) = 0;
    virtual std::vector<HitRegion> hit_regions(int width, int height) const = 0;
};
std::unique_ptr<ILive2DRenderer> make_renderer(bool headless,
                                               const std::string& model_path,
                                               const Json& touch_meshes,
                                               std::string* degraded_reason,
                                               const TextureBudget& texture_budget,
                                               int drawable_width,
                                               int drawable_height,
                                               const AssetLimits& asset_limits);
} // 命名空间 agentluo::live2d_detail
