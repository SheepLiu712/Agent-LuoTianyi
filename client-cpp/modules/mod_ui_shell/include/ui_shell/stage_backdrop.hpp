/**
 * 依赖 GLES、模块内舞台边界与主题，绘制角色下层渐变背景并显式管理图形资源。
 */
#pragma once
#include <agentluo/contracts/json.hpp>
#include <GLES3/gl3.h>
#include <algorithm>
#include <string>
#include <ui_shell/shell_core.hpp>
#include <ui_shell/theme.hpp>

namespace agentluo::ui_shell {

namespace detail {
inline constexpr const char* kVertexShaderSource = R"(#version 300 es
layout(location=0) in vec2 pos;
void main() {
    gl_Position = vec4(pos, 0.0, 1.0);
})";
inline constexpr const char* kFragmentShaderSource = R"(#version 300 es
precision highp float;
out vec4 fragColor;
uniform vec2 uRes;
uniform vec4 uStage;       // x, y, w, h in top-left pixel coords
uniform float uRadius;
uniform float uBorderW;
uniform vec3 uWinBg;
uniform vec3 uBorderCol;
uniform vec3 uGradInner;
uniform vec3 uGradMid;
uniform vec3 uGradOuter;
uniform vec4 uStar;
uniform int uDark;

float sdRoundBox(vec2 p, vec2 b, float r) {
    vec2 q = abs(p) - b + vec2(r);
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

float starDot(vec2 uv, vec2 pos, float rad) {
    float d = length((uv - pos) * vec2(uStage.z, uStage.w));
    return 1.0 - smoothstep(rad * 0.4, rad, d);
}

void main() {
    // Convert GL bottom-left fragcoord to top-left UI coordinates.
    vec2 px = vec2(gl_FragCoord.x, uRes.y - gl_FragCoord.y);
    vec2 center = uStage.xy + uStage.zw * 0.5;
    vec2 halfSize = max(uStage.zw * 0.5, vec2(1.0));
    float d = sdRoundBox(px - center, halfSize, uRadius);

    vec3 col = uWinBg;
    if (d < 1.5) {
        vec2 suv = clamp((px - uStage.xy) / max(uStage.zw, vec2(1.0)), 0.0, 1.0);
        vec2 gCenter = (uDark != 0) ? vec2(0.5, 0.30) : vec2(0.5, 0.35);
        vec2 gScale = (uDark != 0) ? vec2(0.60, 0.42) : vec2(0.65, 0.48);
        float dist = length((suv - gCenter) / gScale);
        vec3 stageCol = mix(uGradInner, uGradMid, smoothstep(0.0, 0.62, dist));
        stageCol = mix(stageCol, uGradOuter, smoothstep(0.58, 1.15, dist));

        if (uDark != 0) {
            float s1 = starDot(suv, vec2(0.18, 0.14), 1.6);
            float s2 = starDot(suv, vec2(0.72, 0.11), 1.2);
            float s3 = starDot(suv, vec2(0.84, 0.26), 1.6);
            float s4 = starDot(suv, vec2(0.30, 0.32), 1.2);
            float s5 = starDot(suv, vec2(0.60, 0.20), 1.2);
            stageCol = mix(stageCol, uStar.rgb, uStar.a * clamp((s1 + s3) * 0.55 + (s2 + s4 + s5) * 0.45, 0.0, 0.75));
        }

        // Anti-aliased inside fill & subtle 1px border.
        float inside = 1.0 - smoothstep(-0.75, 0.75, d);
        float borderBand = (1.0 - smoothstep(-0.5, 0.5, abs(d + uBorderW * 0.5) - uBorderW * 0.5));
        col = mix(uWinBg, stageCol, inside);
        col = mix(col, uBorderCol, borderBand);
    }
    fragColor = vec4(col, 1.0);
})";
} // 命名空间 detail

// 轻量 GLES 3.2 背景渲染器，在 z_order = -100（Live2D 下方）执行。
// 宿主窗口不透明时，绘制不透明窗口背景和圆角舞台卡片渐变（暗色模式另有淡星点），
// 在宠物/透明模式下则保持帧缓冲透明。
class StageBackdropRenderer {
    GLuint program_{0};
    GLuint vertex_array_{0};
    GLuint vertex_buffer_{0};

    static GLuint compile_shader(GLenum type, const char* source) {
        GLuint shader = glCreateShader(type);
        glShaderSource(shader, 1, &source, nullptr);
        glCompileShader(shader);
        GLint compiled = 0;
        glGetShaderiv(shader, GL_COMPILE_STATUS, &compiled);
        if (!compiled) {
            glDeleteShader(shader);
            return 0;
        }
        return shader;
    }

  public:
    void init() {
        if (program_)
            return;
        GLuint vertex_shader = compile_shader(GL_VERTEX_SHADER, detail::kVertexShaderSource);
        GLuint fragment_shader = compile_shader(GL_FRAGMENT_SHADER, detail::kFragmentShaderSource);
        if (!vertex_shader || !fragment_shader) {
            if (vertex_shader)
                glDeleteShader(vertex_shader);
            if (fragment_shader)
                glDeleteShader(fragment_shader);
            return;
        }
        program_ = glCreateProgram();
        glAttachShader(program_, vertex_shader);
        glAttachShader(program_, fragment_shader);
        glLinkProgram(program_);
        glDeleteShader(vertex_shader);
        glDeleteShader(fragment_shader);
        GLint compiled = 0;
        glGetProgramiv(program_, GL_LINK_STATUS, &compiled);
        if (!compiled) {
            glDeleteProgram(program_);
            program_ = 0;
            return;
        }
        const float vertices[] = {-1.f, -1.f, 3.f, -1.f, -1.f, 3.f};
        glGenVertexArrays(1, &vertex_array_);
        glBindVertexArray(vertex_array_);
        glGenBuffers(1, &vertex_buffer_);
        glBindBuffer(GL_ARRAY_BUFFER, vertex_buffer_);
        glBufferData(GL_ARRAY_BUFFER, sizeof(vertices), vertices, GL_STATIC_DRAW);
        glEnableVertexAttribArray(0);
        glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, nullptr);
        glBindVertexArray(0);
        glBindBuffer(GL_ARRAY_BUFFER, 0);
    }

    void destroy() noexcept {
        if (vertex_buffer_) {
            glDeleteBuffers(1, &vertex_buffer_);
            vertex_buffer_ = 0;
        }
        if (vertex_array_) {
            glDeleteVertexArrays(1, &vertex_array_);
            vertex_array_ = 0;
        }
        if (program_) {
            glDeleteProgram(program_);
            program_ = 0;
        }
    }

    void draw(int width,
              int height,
              bool transparent,
              const std::string& theme_id,
              const Json& theme_tokens,
              const UiStageBounds& stage) {
        if (transparent || width <= 0 || height <= 0)
            return;
        if (!program_)
            init();
        if (!program_)
            return;

        const UiTheme theme{theme_id, theme_tokens};
        const ImVec4 window_background = theme.color("win_bg");
        const ImVec4 border = theme.color("border");
        const float radius = theme.metric("card_rounding");
        const float border_width = theme.metric("border_width");
        const bool dark_theme = (theme_id == "dark_moonlight");

        glViewport(0, 0, width, height);
        glDisable(GL_SCISSOR_TEST);
        glDisable(GL_DEPTH_TEST);
        glDisable(GL_CULL_FACE);
        glEnable(GL_BLEND);
        glBlendFuncSeparate(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_ONE, GL_ONE_MINUS_SRC_ALPHA);

        glUseProgram(program_);
        glUniform2f(glGetUniformLocation(program_, "uRes"), static_cast<float>(width), static_cast<float>(height));
        glUniform4f(glGetUniformLocation(program_, "uStage"), stage.x, stage.y, stage.width, stage.height);
        glUniform1f(glGetUniformLocation(program_, "uRadius"), radius);
        glUniform1f(glGetUniformLocation(program_, "uBorderW"), border_width);
        glUniform3f(
            glGetUniformLocation(program_, "uWinBg"), window_background.x, window_background.y, window_background.z);
        glUniform3f(glGetUniformLocation(program_, "uBorderCol"), border.x, border.y, border.z);
        const auto gradient = [&](const char* uniform, const char* name) {
            const auto color = theme.backdrop(name);
            glUniform3f(glGetUniformLocation(program_, uniform),color.x,color.y,color.z);
        };
        gradient("uGradInner", "inner");
        gradient("uGradMid", "mid");
        gradient("uGradOuter", "outer");
        const auto star = theme.backdrop("star");
        glUniform4f(glGetUniformLocation(program_, "uStar"), star.x, star.y, star.z, star.w);
        glUniform1i(glGetUniformLocation(program_, "uDark"), dark_theme ? 1 : 0);

        glBindVertexArray(vertex_array_);
        glDrawArrays(GL_TRIANGLES, 0, 3);
        glBindVertexArray(0);
        glUseProgram(0);
    }
};

} // 命名空间 agentluo::ui_shell
