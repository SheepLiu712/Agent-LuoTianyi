/**
 * 依赖 libpng，限制 PNG 内部暂存分配，并逐行解码到调用方已预约的 RGBA 缓冲。
 */
#pragma once
#include <cstdint>
#include <stdexcept>
#include "texture_budget.hpp"
#include <csetjmp>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <memory>
#include <png.h>
#include <vector>

namespace agentluo::live2d_detail {
#if defined(PNG_USER_MEM_SUPPORTED) && defined(PNG_SETJMP_SUPPORTED) && defined(PNG_READ_EXPAND_SUPPORTED) &&          \
    defined(PNG_READ_FILLER_SUPPORTED) && defined(PNG_READ_GRAY_TO_RGB_SUPPORTED) &&                                   \
    defined(PNG_READ_INTERLACING_SUPPORTED) && defined(PNG_READ_STRIP_16_TO_8_SUPPORTED)
class PngDecoder {
    struct alignas(std::max_align_t) Allocation {
        std::size_t bytes;
    };
    struct Memory {
        std::size_t used{};
    } memory_;
    struct FileCloser {
        void operator()(std::FILE* file) const noexcept { std::fclose(file); }
    };
    std::unique_ptr<std::FILE, FileCloser> file_;
    png_structp png_{};
    png_infop info_{};

    static png_voidp allocate(png_structp png, png_alloc_size_t requested) {
        auto* memory = static_cast<Memory*>(png_get_mem_ptr(png));
        if (!memory || requested > TextureBudget::kDecoderBytes - memory->used ||
            sizeof(Allocation) > TextureBudget::kDecoderBytes - memory->used - requested)
            return nullptr;
        const auto bytes = static_cast<std::size_t>(requested) + sizeof(Allocation);
        auto* allocation = static_cast<Allocation*>(std::malloc(bytes));
        if (!allocation)
            return nullptr;
        allocation->bytes = bytes;
        memory->used += bytes;
        return allocation + 1;
    }
    static void release(png_structp png, png_voidp pointer) {
        if (!pointer)
            return;
        auto* memory = static_cast<Memory*>(png_get_mem_ptr(png));
        auto* allocation = static_cast<Allocation*>(pointer) - 1;
        if (memory)
            memory->used -= allocation->bytes;
        std::free(allocation);
    }
    void clear() noexcept {
        if (png_)
            png_destroy_read_struct(&png_, &info_, nullptr);
    }

  public:
    PngDecoder(const std::filesystem::path& path, const TextureBudget& budget)
        : file_(std::fopen(path.string().c_str(), "rb")) {
        if (!file_)
            throw std::runtime_error("cannot open Cubism PNG");
        try {
            png_ =
                png_create_read_struct_2(PNG_LIBPNG_VER_STRING, nullptr, nullptr, nullptr, &memory_, allocate, release);
            if (!png_)
                throw std::runtime_error("cannot allocate bounded PNG decoder");
            info_ = png_create_info_struct(png_);
            if (!info_)
                throw std::runtime_error("cannot allocate bounded PNG info");
#ifdef PNG_SET_USER_LIMITS_SUPPORTED
            png_set_user_limits(
                png_, static_cast<png_uint_32>(budget.max_dimension), static_cast<png_uint_32>(budget.max_dimension));
            png_set_chunk_malloc_max(png_, 64 * 1024);
            png_set_chunk_cache_max(png_, 16);
#else
            (void)budget;
#endif
        } catch (...) {
            clear();
            throw;
        }
    }
    ~PngDecoder() {
        clear();
    }
    PngDecoder(const PngDecoder&) = delete;
    PngDecoder& operator=(const PngDecoder&) = delete;

    void read(std::uint64_t width, std::uint64_t height, std::vector<png_byte>& pixels) {
        // 跨越 libpng longjmp 的本函数只使用平凡局部变量；资源在外层对象中持有。
        if (setjmp(png_jmpbuf(png_)))
            throw std::runtime_error("PNG decode failed or decoder byte budget exhausted");
        png_init_io(png_, file_.get());
        png_read_info(png_, info_);
        if (png_get_image_width(png_, info_) != width || png_get_image_height(png_, info_) != height)
            throw std::runtime_error("Cubism texture changed during load");
        const auto color = png_get_color_type(png_, info_);
        const auto depth = png_get_bit_depth(png_, info_);
        const bool transparent = png_get_valid(png_, info_, PNG_INFO_tRNS) != 0;
        if (depth == 16)
            png_set_strip_16(png_);
        if (color == PNG_COLOR_TYPE_PALETTE)
            png_set_palette_to_rgb(png_);
        if (color == PNG_COLOR_TYPE_GRAY && depth < 8)
            png_set_expand_gray_1_2_4_to_8(png_);
        if (transparent)
            png_set_tRNS_to_alpha(png_);
        if (!(color & PNG_COLOR_MASK_ALPHA) && !transparent)
            png_set_filler(png_, 255, PNG_FILLER_AFTER);
        if (color == PNG_COLOR_TYPE_GRAY || color == PNG_COLOR_TYPE_GRAY_ALPHA)
            png_set_gray_to_rgb(png_);
        const int passes = png_set_interlace_handling(png_);
        png_read_update_info(png_, info_);
        if (png_get_rowbytes(png_, info_) != width * 4 || pixels.size() != width * height * 4)
            throw std::runtime_error("unexpected Cubism PNG row format");
        for (int pass = 0; pass < passes; ++pass)
            for (std::uint64_t row = 0; row < height; ++row)
                png_read_row(png_, pixels.data() + row * width * 4, nullptr);
        png_read_end(png_, nullptr);
    }
};
#else
// 裁剪版 libpng 缺少预算必需能力时明确降级，不能回退到无界分配。
class PngDecoder {
  public:
    PngDecoder(const std::filesystem::path&, const TextureBudget&) {
        throw std::runtime_error("libpng lacks bounded decoder features");
    }
    void read(std::uint64_t, std::uint64_t, std::vector<png_byte>&) {
        throw std::runtime_error("bounded PNG decoder unavailable");
    }
};
#endif
} // 命名空间 agentluo::live2d_detail
