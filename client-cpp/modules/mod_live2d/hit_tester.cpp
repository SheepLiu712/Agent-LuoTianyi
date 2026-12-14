#include "hit_tester.hpp"
#include <algorithm>
#include <cmath>

namespace agentluo::live2d_detail {
bool HitRegion::contains(float x, float y) const {
    if (x < left || x > right || y < top || y > bottom)
        return false;
    if (triangles.empty())
        return true; // Stub 使用解析矩形区域
    for (const auto& triangle : triangles) {
        auto cross = [](float start_x, float start_y, float end_x, float end_y, float point_x, float point_y) {
            return (end_x - start_x) * (point_y - start_y) - (end_y - start_y) * (point_x - start_x);
        };
        if (std::abs(cross(triangle[0], triangle[1], triangle[2], triangle[3], triangle[4], triangle[5])) < 1e-10f)
            continue;
        const float first_cross = cross(triangle[0], triangle[1], triangle[2], triangle[3], x, y),
                    second_cross = cross(triangle[2], triangle[3], triangle[4], triangle[5], x, y),
                    third_cross = cross(triangle[4], triangle[5], triangle[0], triangle[1], x, y);
        if (!((first_cross < 0 || second_cross < 0 || third_cross < 0) &&
              (first_cross > 0 || second_cross > 0 || third_cross > 0)))
            return true;
    }
    return false;
}
#if AGENTLUO_HAS_CUBISM
std::vector<HitRegion> mesh_regions(csmModel* model,
                                    const Json& meshes,
                                    int width,
                                    int height,
                                    float center_x,
                                    float center_y,
                                    float scale,
                                    float ndc_x,
                                    float ndc_y) {
    std::vector<HitRegion> hits;
    const auto* ids = csmGetDrawableIds(model);
    // Preserve overlap priority, then allow extra areas declared by the model.
    auto append_area = [&](const std::string& area, const Json& names) {
        for (int i = 0; i < csmGetDrawableCount(model); ++i) {
            if (std::find(names.begin(), names.end(), ids[i]) == names.end() ||
                csmGetDrawableOpacities(model)[i] <= .01f || !(csmGetDrawableDynamicFlags(model)[i] & csmIsVisible))
                continue;
            const auto* points = csmGetDrawableVertexPositions(model)[i];
            const auto* indices = csmGetDrawableIndices(model)[i];
            const int vertex_count = csmGetDrawableVertexCounts(model)[i];
            const int count = csmGetDrawableIndexCounts(model)[i];
            if (!points || !indices || vertex_count <= 0)
                continue;
            HitRegion hit{area, 1, 1, 0, 0, {}};
            for (int j = 0; j + 2 < count; j += 3) {
                if (indices[j] >= vertex_count || indices[j + 1] >= vertex_count || indices[j + 2] >= vertex_count)
                    continue;
                std::array<float, 6> triangle{};
                for (int corner = 0; corner < 3; ++corner) {
                    const auto& point = points[indices[j + corner]];
                    const float x = .5f + ((point.X - center_x) * scale * height / width + ndc_x) * .5f;
                    const float y = .5f - ((point.Y - center_y) * scale + ndc_y) * .5f;
                    triangle[2 * corner] = x;
                    triangle[2 * corner + 1] = y;
                    hit.left = std::min(hit.left, x);
                    hit.right = std::max(hit.right, x);
                    hit.top = std::min(hit.top, y);
                    hit.bottom = std::max(hit.bottom, y);
                }
                hit.triangles.push_back(triangle);
            }
            if (!hit.triangles.empty())
                hits.push_back(std::move(hit));
        }
    };
    for (const auto* area : {"头", "手", "身体"})
        append_area(area, meshes.at(area));
    for (const auto& [area, names] : meshes.items())
        if (area != "头" && area != "手" && area != "身体")
            append_area(area, names);
    return hits;
}
#endif
} // namespace agentluo::live2d_detail
