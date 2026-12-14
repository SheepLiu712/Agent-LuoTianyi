/**
 * 依赖：GLES 与渲染帧类型；功能：共享着色器构建、眨眼时序和舞台映射，隔离绘制后端细节。
 */
#pragma once
#include <cmath>
#include <stdexcept>
#include <string>
#include "cubism_renderer.hpp"
#include <GLES3/gl3.h>

namespace agentluo::live2d_detail {
inline constexpr int kShaderLogCapacityBytes = 2048;
inline constexpr float kBlinkPeriodSeconds = 4.2f;
inline constexpr float kBlinkCenterSeconds = 0.16f;
inline constexpr float kBlinkHalfWidthSeconds = 0.13f;
inline float blink_amount(double elapsed_seconds) {
    const float phase_seconds = std::fmod(static_cast<float>(elapsed_seconds), kBlinkPeriodSeconds);
    return std::max(0.f, 1.f - std::abs(phase_seconds - kBlinkCenterSeconds) / kBlinkHalfWidthSeconds);
}
struct StageTransform {
    float ndc_x{}, ndc_y{}, scale{1.f};
    int scissor_x{}, scissor_y{}, scissor_width{}, scissor_height{};
    bool scissored{};
};
inline StageTransform stage_transform(const Frame& frame, float fit_ratio) {
    StageTransform transform;
    transform.scissor_width = frame.width;
    transform.scissor_height = frame.height;
    const auto& stage = frame.stage;
    if (stage.width <= 0 || stage.height <= 0)
        return transform;
    const float center_x = stage.x + stage.width * .5f + stage.stage_offset_x;
    const float center_y = stage.y + stage.height * .5f + stage.stage_offset_y;
    transform.ndc_x = 2.f * center_x / frame.width - 1.f;
    transform.ndc_y = 1.f - 2.f * center_y / frame.height;
    transform.scale = stage.height / frame.height * fit_ratio * stage.stage_scale;
    transform.scissor_x = static_cast<int>(std::floor(stage.x));
    transform.scissor_y = frame.height - static_cast<int>(std::ceil(stage.y + stage.height));
    transform.scissor_width = static_cast<int>(std::ceil(stage.x + stage.width)) - transform.scissor_x;
    transform.scissor_height = frame.height - transform.scissor_y - static_cast<int>(std::floor(stage.y));
    transform.scissored = true;
    return transform;
}
inline GLuint shader(GLenum type, const char* source) {
    GLuint shader_id = glCreateShader(type);
    glShaderSource(shader_id, 1, &source, nullptr);
    glCompileShader(shader_id);
    GLint compiled{};
    glGetShaderiv(shader_id, GL_COMPILE_STATUS, &compiled);
    if (!compiled) {
        char message[kShaderLogCapacityBytes]{};
        glGetShaderInfoLog(shader_id, sizeof(message), nullptr, message);
        glDeleteShader(shader_id);
        throw std::runtime_error(std::string("Live2D shader: ") + message);
    }
    return shader_id;
}
inline GLuint program(const char* vertex_source, const char* fragment_source) {
    GLuint vertex_shader = shader(GL_VERTEX_SHADER, vertex_source), fragment_shader{};
    try {
        fragment_shader = shader(GL_FRAGMENT_SHADER, fragment_source);
    } catch (...) {
        glDeleteShader(vertex_shader);
        throw;
    }
    GLuint program_id = glCreateProgram();
    glAttachShader(program_id, vertex_shader);
    glAttachShader(program_id, fragment_shader);
    glLinkProgram(program_id);
    glDeleteShader(vertex_shader);
    glDeleteShader(fragment_shader);
    GLint compiled{};
    glGetProgramiv(program_id, GL_LINK_STATUS, &compiled);
    if (!compiled) {
        char message[kShaderLogCapacityBytes]{};
        glGetProgramInfoLog(program_id, sizeof(message), nullptr, message);
        glDeleteProgram(program_id);
        throw std::runtime_error(std::string("Live2D program: ") + message);
    }
    return program_id;
}
} // 命名空间 agentluo::live2d_detail
