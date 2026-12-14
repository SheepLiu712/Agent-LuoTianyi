/**
 * 依赖模块配置与整数运算，在 PNG 解码和 GL 分配前计算纹理、mipmap 及临时副本峰值。
 */
#pragma once
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <string>
#include <algorithm>
#include <cstdint>
#include <stdexcept>

namespace agentluo::live2d_detail {
class MaskBudgetError final : public std::length_error {
  public:
    MaskBudgetError() : std::length_error("Live2D mask exceeds byte budget") {
    }
};
struct TextureBudget {
    std::uint64_t max_dimension{2048};
    std::uint64_t single_bytes{4 * 1024 * 1024};
    std::uint64_t total_bytes{32 * 1024 * 1024};
    std::uint64_t mask_bytes{4 * 1024 * 1024};
    static constexpr std::size_t kMaxTextures = 32;
    static constexpr std::uint64_t kDecoderBytes = 1024 * 1024;

    explicit TextureBudget(const Json& config = Json::object()) {
        const auto read_limit = [&](const char* key, std::uint64_t fallback, std::uint64_t ceiling) {
            const auto found = config.find(key);
            if (found == config.end())
                return fallback;
            if (!found->is_number_integer() || found->get<double>() <= 0)
                throw std::invalid_argument(std::string(key) + " must be a positive integer");
            const auto bytes = found->get<std::uint64_t>();
            if (bytes > ceiling)
                throw std::invalid_argument(std::string(key) + " exceeds supported budget");
            return bytes;
        };
        max_dimension = read_limit("texture_max_dimension", max_dimension, 8192);
        single_bytes = read_limit("texture_max_bytes", single_bytes, 64 * 1024 * 1024);
        total_bytes = read_limit("texture_total_bytes", total_bytes, 256 * 1024 * 1024);
        mask_bytes = read_limit("mask_max_bytes", mask_bytes, 32 * 1024 * 1024);
        if (single_bytes > total_bytes || 2 * mask_bytes >= total_bytes)
            throw std::invalid_argument("inconsistent Live2D texture budget");
    }

    std::uint64_t rgba_bytes(std::uint64_t width, std::uint64_t height) const {
        if (!width || !height || width > max_dimension || height > max_dimension)
            throw std::length_error("Live2D texture dimension exceeds budget");
        const auto bytes = width * height * 4;
        if (bytes > single_bytes)
            throw std::length_error("Live2D texture exceeds single byte budget");
        return bytes;
    }
    std::uint64_t mipmap_bytes(std::uint64_t width, std::uint64_t height) const {
        (void)rgba_bytes(width, height);
        std::uint64_t bytes = 0;
        for (;;) {
            bytes += width * height * 4;
            if (width == 1 && height == 1)
                return bytes;
            width = std::max<std::uint64_t>(1, width / 2);
            height = std::max<std::uint64_t>(1, height / 2);
        }
    }
    void check_peak(std::uint64_t resident_bytes, std::uint64_t largest_rgba_bytes) const {
        // 常驻链 + CPU 像素/上传/mipmap 暂存 + 新旧 mask + 有界 PNG 解码器。
        if (resident_bytes > total_bytes || largest_rgba_bytes > single_bytes ||
            3 * largest_rgba_bytes + 2 * mask_bytes + kDecoderBytes > total_bytes - resident_bytes)
            throw std::length_error("Live2D texture peak exceeds total byte budget");
    }
    void check_mask(int width, int height) const {
        if (width <= 0 || height <= 0 ||
            static_cast<std::uint64_t>(width) > mask_bytes / 4 / static_cast<std::uint64_t>(height))
            throw MaskBudgetError();
    }
};
struct TextureFootprint {
    std::uint64_t resident_bytes{}, largest_rgba_bytes{};
    std::size_t count{};
    void add(const TextureBudget& budget, std::uint64_t width, std::uint64_t height) {
        if (count >= TextureBudget::kMaxTextures)
            throw std::length_error("Cubism texture count exceeds budget");
        const auto resident = resident_bytes + budget.mipmap_bytes(width, height);
        const auto largest = std::max(largest_rgba_bytes, budget.rgba_bytes(width, height));
        budget.check_peak(resident, largest);
        resident_bytes = resident;
        largest_rgba_bytes = largest;
        ++count;
    }
};
} // 命名空间 agentluo::live2d_detail
