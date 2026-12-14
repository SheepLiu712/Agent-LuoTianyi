/**
 * 依赖：显示服务、GLES 与可选 Cubism Core；功能：模型渲染与命中区域，维持 Stub 降级和释放语义。
 */
#include "mask_support.hpp"
#include "stub_renderer.hpp"
#include <agentluo/contracts/json.hpp>
#include <agentluo/kernel/logger.hpp>
#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#if AGENTLUO_HAS_CUBISM
#include "motion_controller.hpp"
#include "png_decoder.hpp"
#include <Live2DCubismCore.h>
#include <filesystem>
#include <fstream>
#include <limits>
#include <map>
#include <new>
#include <numeric>
#include <png.h>

namespace agentluo::live2d_detail {
namespace {
constexpr float kCubismStageFitRatio = 0.90f;
class Cubism5Renderer final : public ILive2DRenderer {
    // Must outlive all reservations (members are destroyed in reverse order).
    AssetBudget asset_budget_;
    TextureBudget texture_budget_;
    struct TextureSize {
        std::uint64_t width, height;
    };
    std::vector<TextureSize> texture_sizes_;
    AlignedBuffer moc_memory_, model_memory_;
    csmMoc* moc_{};
    csmModel* model_{};
    Json setting_, touch_meshes_;
    MotionController motion_;
    GLuint program_{}, vertex_array_{}, vertex_buffer_{}, index_buffer_{}, mask_framebuffer_{}, mask_texture_{};
    int mask_width_{}, mask_height_{};
    std::vector<GLuint> textures_;
    float center_x_{}, center_y_{}, scale_{1};
    float last_ndc_x_{0.f}, last_ndc_y_{0.f}, last_effective_scale_{1.f};
    TextureSize texture_size(const std::filesystem::path& path) const {
        if (!std::filesystem::is_regular_file(path) ||
            std::filesystem::file_size(path) > texture_budget_.single_bytes + 64 * 1024)
            throw std::length_error("Cubism PNG file exceeds byte budget");
        std::ifstream input(path, std::ios::binary);
        std::array<unsigned char, 24> header{};
        if (!input.read(reinterpret_cast<char*>(header.data()), header.size()) ||
            png_sig_cmp(header.data(), 0, 8) != 0 || header[8] != 0 || header[9] != 0 || header[10] != 0 ||
            header[11] != 13 || header[12] != 'I' || header[13] != 'H' || header[14] != 'D' || header[15] != 'R')
            throw std::runtime_error("invalid Cubism PNG header");
        const auto dimension = [&](std::size_t offset) {
            std::uint64_t value = 0;
            for (std::size_t index = offset; index < offset + 4; ++index)
                value = (value << 8) | header[index];
            return value;
        };
        TextureSize size{dimension(16), dimension(20)};
        (void)texture_budget_.rgba_bytes(size.width, size.height);
        return size;
    }
    void preflight_textures(const std::filesystem::path& base, const Json& files) {
        if (!files.is_array() || files.size() > TextureBudget::kMaxTextures)
            throw std::length_error("Cubism texture count exceeds budget");
        TextureFootprint footprint;
        auto metadata =
            asset_budget_.reserve(files.size() * (sizeof(TextureSize) + sizeof(GLuint)) * 2, "texture metadata");
        texture_sizes_.reserve(files.size());
        for (const auto& file : files) {
            const auto size = texture_size(base / file.get<std::string>());
            footprint.add(texture_budget_, size.width, size.height);
            texture_sizes_.push_back(size);
        }
        metadata.retain();
    }
    GLuint texture(const std::filesystem::path& path, const TextureSize& expected_size) {
        const auto size = texture_size(path);
        if (size.width != expected_size.width || size.height != expected_size.height)
            throw std::runtime_error("Cubism texture changed after preflight");
        PngDecoder decoder(path, texture_budget_);
        std::vector<png_byte> pixels(static_cast<std::size_t>(texture_budget_.rgba_bytes(size.width, size.height)));
        decoder.read(size.width, size.height, pixels);
        GLuint id{};
        glGenTextures(1, &id);
        glBindTexture(GL_TEXTURE_2D, id);
        glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
        glTexImage2D(GL_TEXTURE_2D,
                     0,
                     GL_RGBA,
                     static_cast<GLsizei>(size.width),
                     static_cast<GLsizei>(size.height),
                     0,
                     GL_RGBA,
                     GL_UNSIGNED_BYTE,
                     pixels.data());
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR_MIPMAP_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        glGenerateMipmap(GL_TEXTURE_2D);
        if (glGetError() != GL_NO_ERROR) {
            glDeleteTextures(1, &id);
            throw std::runtime_error("Cubism texture upload failed");
        }
        return id;
    }
    void resize_mask(int width, int height) {
        texture_budget_.check_mask(width, height);
        if (width == mask_width_ && height == mask_height_)
            return;
        glBindTexture(GL_TEXTURE_2D, mask_texture_);
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, width, height, 0, GL_RGBA, GL_UNSIGNED_BYTE, nullptr);
        glBindFramebuffer(GL_FRAMEBUFFER, mask_framebuffer_);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, mask_texture_, 0);
        if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE)
            throw std::runtime_error("Cubism mask framebuffer incomplete");
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        mask_width_ = width;
        mask_height_ = height;
    }
    void mesh(int index, const Frame& frame, bool mask, bool clipped) {
        if (index < 0 || index >= csmGetDrawableCount(model_))
            return; // Core 可能以 -1 表示未导出的遮罩。
        const int count = csmGetDrawableVertexCounts(model_)[index];
        const int texture_index = csmGetDrawableTextureIndices(model_)[index];
        if (count <= 0 || texture_index < 0 || static_cast<std::size_t>(texture_index) >= textures_.size())
            return;
        const auto* positions = csmGetDrawableVertexPositions(model_)[index];
        const auto* texture_coordinates = csmGetDrawableVertexUvs(model_)[index];
        // 未变化的位置仍然有效，变化标记仅用于跳过上传。
        if (!positions || !texture_coordinates)
            return;
        std::vector<float> data;
        data.reserve(static_cast<std::size_t>(count) * 4);
        for (int i = 0; i < count; ++i)
            data.insert(data.end(),
                        {positions[i].X, positions[i].Y, texture_coordinates[i].X, 1 - texture_coordinates[i].Y});
        glBindBuffer(GL_ARRAY_BUFFER, vertex_buffer_);
        glBufferData(GL_ARRAY_BUFFER, data.size() * sizeof(float), data.data(), GL_STREAM_DRAW);
        glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, index_buffer_);
        const int indices = csmGetDrawableIndexCounts(model_)[index];
        if (indices <= 0 || !csmGetDrawableIndices(model_)[index])
            return;
        glBufferData(GL_ELEMENT_ARRAY_BUFFER,
                     indices * sizeof(unsigned short),
                     csmGetDrawableIndices(model_)[index],
                     GL_STREAM_DRAW);
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, textures_[texture_index]);
        glActiveTexture(GL_TEXTURE1);
        glBindTexture(GL_TEXTURE_2D, clipped ? mask_texture_ : 0);
        glActiveTexture(GL_TEXTURE0);
        const auto flags = csmGetDrawableConstantFlags(model_)[index];
        glUniform1f(glGetUniformLocation(program_, "opacity"), mask ? 1.f : csmGetDrawableOpacities(model_)[index]);
        glUniform1i(glGetUniformLocation(program_, "clipped"), clipped);
        glUniform1i(glGetUniformLocation(program_, "inverted"), (flags & csmIsInvertedMask) != 0);
        glUniform1i(glGetUniformLocation(program_, "maskPass"), mask);
        const auto multiply = csmGetDrawableMultiplyColors(model_)[index],
                   screen = csmGetDrawableScreenColors(model_)[index];
        glUniform3f(glGetUniformLocation(program_, "multiplyColor"), multiply.X, multiply.Y, multiply.Z);
        glUniform3f(glGetUniformLocation(program_, "screenColor"), screen.X, screen.Y, screen.Z);
        glUniform2f(glGetUniformLocation(program_, "screen"), frame.width, frame.height);
        if (!mask && (flags & csmBlendAdditive))
            glBlendFuncSeparate(GL_SRC_ALPHA, GL_ONE, GL_ZERO, GL_ONE);
        else if (!mask && (flags & csmBlendMultiplicative))
            glBlendFuncSeparate(GL_DST_COLOR, GL_ONE_MINUS_SRC_ALPHA, GL_ZERO, GL_ONE);
        else
            glBlendFuncSeparate(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
        if (flags & csmIsDoubleSided)
            glDisable(GL_CULL_FACE);
        else {
            glEnable(GL_CULL_FACE);
            glFrontFace(GL_CCW);
        }
        glDrawElements(GL_TRIANGLES, indices, GL_UNSIGNED_SHORT, nullptr);
    }
    void clear() noexcept {
        if (!textures_.empty())
            glDeleteTextures(static_cast<GLsizei>(textures_.size()), textures_.data());
        if (mask_framebuffer_)
            glDeleteFramebuffers(1, &mask_framebuffer_);
        if (mask_texture_)
            glDeleteTextures(1, &mask_texture_);
        if (index_buffer_)
            glDeleteBuffers(1, &index_buffer_);
        if (vertex_buffer_)
            glDeleteBuffers(1, &vertex_buffer_);
        if (vertex_array_)
            glDeleteVertexArrays(1, &vertex_array_);
        if (program_)
            glDeleteProgram(program_);
    }

    void initialize_model(const std::string& path) {
        const std::filesystem::path model_path(path), base = model_path.parent_path();
        setting_ = read_asset_json(model_path, asset_budget_);
        const auto& references = setting_.at("FileReferences");
        preflight_textures(base, references.at("Textures"));
        std::ifstream moc_file(base / references.at("Moc").get<std::string>(), std::ios::binary | std::ios::ate);
        if (!moc_file)
            throw std::runtime_error("cannot open Cubism moc3");
        const auto size = moc_file.tellg();
        if (size <= 0)
            throw std::runtime_error("empty Cubism moc3");
        // Reject before allocating/reading the moc. The same ledger remains
        // charged when Core subsequently supplies its in-place model size.
        asset_budget_.check(static_cast<std::uint64_t>(size), "moc3");
        moc_memory_.allocate(asset_budget_, static_cast<std::size_t>(size), csmAlignofMoc, "moc3");
        moc_file.seekg(0);
        moc_file.read(static_cast<char*>(moc_memory_.data()), static_cast<std::streamsize>(size));
        if (!moc_file || moc_file.peek() != std::char_traits<char>::eof())
            throw std::runtime_error("Cubism moc3 changed during read");
        if (!csmHasMocConsistency(moc_memory_.data(), static_cast<unsigned int>(size)))
            throw std::runtime_error("inconsistent Cubism moc3");
        moc_ = csmReviveMocInPlace(moc_memory_.data(), static_cast<unsigned int>(size));
        if (!moc_)
            throw std::runtime_error("Cubism Core rejected moc3");
        const auto model_size = csmGetSizeofModel(moc_);
        model_memory_.allocate(asset_budget_, model_size, csmAlignofModel, "Core model");
        model_ = csmInitializeModelInPlace(moc_, model_memory_.data(), model_size);
        if (!model_)
            throw std::runtime_error("Cubism model initialization failed");
        csmVector2 canvas{}, origin{};
        float pixels_per_unit{};
        csmReadCanvasInfo(model_, &canvas, &origin, &pixels_per_unit);
        if (pixels_per_unit <= 0 || canvas.Y <= 0)
            throw std::runtime_error("invalid Cubism canvas");
        center_x_ = (canvas.X * .5f - origin.X) / pixels_per_unit;
        center_y_ = (origin.Y - canvas.Y * .5f) / pixels_per_unit;
        scale_ = 1.8f / (canvas.Y / pixels_per_unit);
        last_effective_scale_ = scale_;
        load_model_assets(base, references);
    }
    void load_model_assets(const std::filesystem::path& base, const Json& references) {
        motion_.initialize(model_, asset_budget_, base, references);
        textures_.reserve(references.at("Textures").size());
        std::size_t texture_index = 0;
        for (const auto& file : references.at("Textures")) {
            const auto id = texture(base / file.get<std::string>(), texture_sizes_.at(texture_index++));
            textures_.push_back(id);
        }
    }
    void initialize_graphics() {
        constexpr const char* kVertexSource = R"(#version 300 es
layout(location=0) in vec2 position;layout(location=1) in vec2 texcoord;
uniform vec2 center;uniform vec2 scale;uniform vec2 ndcOffset;out vec2 uv;
void main(){uv=texcoord;gl_Position=vec4((position-center)*scale+ndcOffset,0.,1.);})";
        constexpr const char* kFragmentSource = R"(#version 300 es
precision highp float;in vec2 uv;out vec4 color;
uniform sampler2D image;uniform sampler2D maskImage;uniform float opacity;
uniform bool clipped,inverted,maskPass;uniform vec2 screen;uniform vec3 multiplyColor,screenColor;
void main(){vec4 t=texture(image,uv);float a=t.a*opacity;
if(clipped){float m=texture(maskImage,gl_FragCoord.xy/screen).a;a*=inverted?1.-m:m;}
vec3 rgb=t.rgb*multiplyColor;rgb=rgb+screenColor-rgb*screenColor;
color=vec4(maskPass?vec3(1.):rgb,a);})";
        program_ = program(kVertexSource, kFragmentSource);
        glGenVertexArrays(1, &vertex_array_);
        glBindVertexArray(vertex_array_);
        glGenBuffers(1, &vertex_buffer_);
        glGenBuffers(1, &index_buffer_);
        glBindBuffer(GL_ARRAY_BUFFER, vertex_buffer_);
        glEnableVertexAttribArray(0);
        glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 4 * sizeof(float), nullptr);
        glEnableVertexAttribArray(1);
        glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 4 * sizeof(float), reinterpret_cast<void*>(2 * sizeof(float)));
        glGenFramebuffers(1, &mask_framebuffer_);
        glGenTextures(1, &mask_texture_);
        glBindTexture(GL_TEXTURE_2D, mask_texture_);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        glBindVertexArray(0);
        csmUpdateModel(model_);
    }

  public:
    Cubism5Renderer(const std::string& path,
                    const Json& meshes,
                    const TextureBudget& budget,
                    const AssetLimits& asset_limits)
        : asset_budget_(asset_limits), texture_budget_(budget) {
        try {
            auto metadata = asset_budget_.reserve(asset_json_copy_bytes(meshes), "touch mesh configuration");
            touch_meshes_ = meshes;
            metadata.retain();
            initialize_model(path);
            initialize_graphics();
        } catch (...) {
            clear();
            throw;
        }
    }
    ~Cubism5Renderer() override {
        clear();
    }
    const char* backend() const override {
        return "cubism5";
    }
    void draw(const Frame& frame) override {
        motion_.update_model(frame);
        resize_mask(frame.width, frame.height);
        glUseProgram(program_);
        glBindVertexArray(vertex_array_);
        glUniform1i(glGetUniformLocation(program_, "image"), 0);
        glUniform1i(glGetUniformLocation(program_, "maskImage"), 1);
        const auto transform = stage_transform(frame, kCubismStageFitRatio);
        const auto [ndc_x, ndc_y, stage_fit, scissor_x, scissor_y, scissor_width, scissor_height, scissored] =
            transform;
        const float effective_scale = scale_ * stage_fit;
        last_ndc_x_ = ndc_x;
        last_ndc_y_ = ndc_y;
        last_effective_scale_ = effective_scale;
        glUniform2f(glGetUniformLocation(program_, "center"), center_x_, center_y_);
        glUniform2f(
            glGetUniformLocation(program_, "scale"), effective_scale * frame.height / frame.width, effective_scale);
        glUniform2f(glGetUniformLocation(program_, "ndcOffset"), ndc_x, ndc_y);
        std::vector<int> order(static_cast<std::size_t>(csmGetDrawableCount(model_)));
        std::iota(order.begin(), order.end(), 0);
        const auto* orders = csmGetRenderOrders(model_);
        std::stable_sort(order.begin(), order.end(), [&](int first, int second) {
            return orders[first] < orders[second];
        });
        for (int i : order) {
            if (!(csmGetDrawableDynamicFlags(model_)[i] & csmIsVisible) || csmGetDrawableOpacities(model_)[i] <= 0)
                continue;
            const int mask_count = csmGetDrawableMaskCounts(model_)[i];
            if (mask_count > 0) {
                // 使用完整绘制空间的透明度遮罩，支持反向遮罩且不受模板位数限制。
                if (scissored)
                    glDisable(GL_SCISSOR_TEST);
                glBindFramebuffer(GL_FRAMEBUFFER, mask_framebuffer_);
                glClearColor(0, 0, 0, 0);
                glClear(GL_COLOR_BUFFER_BIT);
                for (const int mask_index : mask_drawables(csmGetDrawableMasks(model_)[i], mask_count))
                    mesh(mask_index, frame, true, false);
                glBindFramebuffer(GL_FRAMEBUFFER, 0);
            }
            if (scissored) {
                glEnable(GL_SCISSOR_TEST);
                glScissor(scissor_x, scissor_y, scissor_width, scissor_height);
            }
            mesh(i, frame, false, mask_count > 0);
        }
        if (scissored)
            glDisable(GL_SCISSOR_TEST);
        glBindVertexArray(0);
        glDisable(GL_CULL_FACE);
        glActiveTexture(GL_TEXTURE0);
        glBlendFuncSeparate(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
    }
    std::vector<HitRegion> hit_regions(int width, int height) const override {
        return mesh_regions(model_,
                            touch_meshes_,
                            width,
                            height,
                            center_x_,
                            center_y_,
                            last_effective_scale_,
                            last_ndc_x_,
                            last_ndc_y_);
    }
};
} // 匿名命名空间
} // 命名空间 agentluo::live2d_detail
#endif

namespace agentluo::live2d_detail {
std::unique_ptr<ILive2DRenderer> make_renderer(bool headless,
                                               const std::string& path,
                                               const Json& meshes,
                                               std::string* degraded_reason,
                                               const TextureBudget& texture_budget,
                                               int drawable_width,
                                               int drawable_height,
                                               const AssetLimits& asset_limits) {
    std::string reason;
#if AGENTLUO_HAS_CUBISM
    std::error_code error;
    if (path.empty() || !std::filesystem::is_regular_file(path, error))
        reason = "model_file_missing";
    else if (headless)
        reason = "headless_test";
    else {
        try {
            texture_budget.check_mask(drawable_width, drawable_height);
            auto renderer = std::make_unique<Cubism5Renderer>(path, meshes, texture_budget, asset_limits);
            if (degraded_reason)
                degraded_reason->clear();
            return renderer;
        } catch (const std::exception& error) {
            reason = dynamic_cast<const MaskBudgetError*>(&error)    ? "mask_budget_exceeded"
                     : dynamic_cast<const AssetBudgetError*>(&error) ? "asset_budget_exceeded"
                                                                     : "model_load_failed";
            log(LogLevel::Warning, "live2d", std::string("Cubism model fallback: ") + error.what());
        }
    }
#else
    (void)path;
    (void)meshes;
    (void)texture_budget;
    (void)drawable_width;
    (void)drawable_height;
    (void)asset_limits;
    reason = "cubism_sdk_unavailable";
#endif
    if (degraded_reason)
        *degraded_reason = std::move(reason);
    return std::make_unique<StubLive2DRenderer>(headless);
}
} // 命名空间 agentluo::live2d_detail
