#pragma once
#if AGENTLUO_HAS_CUBISM
#include "cubism_renderer.hpp"
#include "json_assets.hpp"
#include <Live2DCubismCore.h>
#include <limits>
#include <map>

namespace agentluo::live2d_detail {
class MotionController {
    csmModel* model_{};
    JsonAssets expressions_, motions_;
    const Json* expression_{};
    const Json* motion_{};
    double motion_start_seconds_{};
    std::uint64_t expression_revision_{std::numeric_limits<std::uint64_t>::max()}, motion_revision_{};
    std::vector<float> defaults_;
    std::map<std::string, int> parameters_, parts_;
    void parameter(const std::string& id, float value, const std::string& mode = "Overwrite");

  public:
    void
    initialize(csmModel* model, AssetBudget& asset_budget, const std::filesystem::path& base, const Json& references);
    void update_model(const Frame& frame);
};
} // namespace agentluo::live2d_detail
#endif
