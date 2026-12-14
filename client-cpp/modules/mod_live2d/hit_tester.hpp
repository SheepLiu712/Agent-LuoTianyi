#pragma once
#include <agentluo/contracts/json.hpp>
#include <array>
#include <string>
#include <vector>
#if AGENTLUO_HAS_CUBISM
#include <Live2DCubismCore.h>
#endif

namespace agentluo::live2d_detail {
struct HitRegion {
    std::string area;
    float left, top, right, bottom;
    std::vector<std::array<float, 6>> triangles;
    bool contains(float x, float y) const;
};
#if AGENTLUO_HAS_CUBISM
std::vector<HitRegion> mesh_regions(csmModel* model,
                                    const Json& meshes,
                                    int width,
                                    int height,
                                    float center_x,
                                    float center_y,
                                    float scale,
                                    float ndc_x,
                                    float ndc_y);
#endif
} // namespace agentluo::live2d_detail
