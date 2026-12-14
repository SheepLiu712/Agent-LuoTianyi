/**
 * 依赖：渲染接口与 GLES 公共辅助；功能：独立实现 Stub 绘制和命中映射，保持无窗口路径无图形调用。
 */
#pragma once
#include <cstdint>
#include <string>
#include <utility>
#include <vector>
#include "render_support.hpp"

namespace agentluo::live2d_detail {
inline constexpr float kStubStageFitRatio = 0.94f;
// 无图形调用的命中区域计算同时用于无窗口逻辑测试。
inline std::vector<HitRegion> stub_regions(int width, int height) {
    const float scale = static_cast<float>(height) / width;
    auto region = [scale](std::string area, float left, float top, float right, float bottom) {
        return HitRegion{
            std::move(area), .5f + left * scale * .5f, .5f - top * .5f, .5f + right * scale * .5f, .5f - bottom * .5f};
    };
    return {region("头", -.43f, .82f, .43f, .08f),
            region("手", -.65f, -.2f, -.36f, -.64f),
            region("手", .36f, -.2f, .65f, -.64f),
            region("身体", -.30f, .07f, .30f, -.94f)};
}
inline constexpr const char* kStubVertexSource = R"(#version 300 es
layout(location=0) in vec2 position;
out vec2 uv;
void main(){uv=position*.5+.5;gl_Position=vec4(position,0.,1.);})";
inline constexpr const char* kStubFragmentSource = R"(#version 300 es
precision highp float;
in vec2 uv; out vec4 color;
uniform float clockTime, mouth, warmth, blink, gesture, stageScale;
uniform vec2 resolution, stageOffset;
float ellipse(vec2 p,vec2 c,vec2 r){return (length((p-c)/r)-1.)*min(r.x,r.y);}
float box(vec2 p,vec2 c,vec2 r,float radius){vec2 q=abs(p-c)-r+radius;
return length(max(q,0.))+min(max(q.x,q.y),0.)-radius;
}
vec4 ink=vec4(0.);
void paint(float d,vec3 c){float a=1.-smoothstep(-.002,.003,d);ink=vec4(mix(ink.rgb,c,a),a+ink.a*(1.-a));}
void main(){
 vec2 ndc=(uv*2.-1.)-stageOffset;
 vec2 p=(ndc/stageScale)*vec2(resolution.x/resolution.y,1.);
 p.y-=sin(clockTime*2.)*.008;
 p.x+=sin(p.y*2.)*gesture*.055;
 vec3 hair=mix(vec3(.12,.52,.61),vec3(.35,.57,.72),warmth);
 vec3 dark=vec3(.08,.15,.23), trim=vec3(.3,.86,.83), skin=vec3(1.,.87,.77);
 // 双马尾、袖口、裙装、鞋与发光饰边。
 paint(ellipse(p,vec2(-.39,.03),vec2(.13,.62)),hair*.72);
 paint(ellipse(p,vec2(.39,.03),vec2(.13,.62)),hair*.72);
 paint(ellipse(p,vec2(-.52,-.38),vec2(.12,.22)),dark);
 paint(ellipse(p,vec2(.52,-.38),vec2(.12,.22)),dark);
 paint(ellipse(p,vec2(-.53,-.54),vec2(.075,.09)),skin);
 paint(ellipse(p,vec2(.53,-.54),vec2(.075,.09)),skin);
 paint(box(p,vec2(-.13,-.84),vec2(.085,.09),.045),dark);
 paint(box(p,vec2(.13,-.84),vec2(.085,.09),.045),dark);
 paint(ellipse(p,vec2(0.,-.43),vec2(.29,.41)),dark);
 paint(box(p,vec2(0.,-.66),vec2(.25,.025),.018),trim);
 paint(ellipse(p,vec2(0.,-.18),vec2(.21,.17)),vec3(.91,.95,.93));
 paint(box(p,vec2(0.,-.32),vec2(.035,.14),.02),trim);
 paint(ellipse(p,vec2(0.,.42),vec2(.36,.37)),hair*.8);
 paint(ellipse(p,vec2(0.,.36),vec2(.285,.285)),skin);
 // 刘海与高光。
 paint(ellipse(p,vec2(-.16,.64),vec2(.18,.13)),hair);
 paint(ellipse(p,vec2(.10,.66),vec2(.20,.13)),hair);
 paint(ellipse(p,vec2(-.29,.45),vec2(.065,.22)),hair);
 paint(ellipse(p,vec2(.29,.45),vec2(.065,.22)),hair);
 paint(ellipse(p,vec2(-.32,.73),vec2(.09,.055)),trim);
 paint(ellipse(p,vec2(.32,.73),vec2(.09,.055)),trim);
 float eyeH=mix(.065,.006,blink);
 paint(ellipse(p,vec2(-.11,.37),vec2(.046,eyeH)),dark);
 paint(ellipse(p,vec2(.11,.37),vec2(.046,eyeH)),dark);
 if(blink<.7){
 paint(ellipse(p,vec2(-.105,.36),vec2(.028,.039)),vec3(.22,.69,.61));
 paint(ellipse(p,vec2(.115,.36),vec2(.028,.039)),vec3(.22,.69,.61));
 paint(ellipse(p,vec2(-.122,.395),vec2(.012)),vec3(1.));
 paint(ellipse(p,vec2(.098,.395),vec2(.012)),vec3(1.));}
 paint(ellipse(p,vec2(-.19,.265),vec2(.045,.018)),vec3(.97,.59,.60));
 paint(ellipse(p,vec2(.19,.265),vec2(.045,.018)),vec3(.97,.59,.60));
 paint(ellipse(p,vec2(0.,.205),vec2(.04,.006+mouth*.052)),vec3(.38,.13,.22));
 if(mouth>.15)paint(ellipse(p,vec2(0.,.18),vec2(.025,mouth*.016)),vec3(1.,.53,.60));
 color=ink;
})";

class StubLive2DRenderer final : public ILive2DRenderer {
    GLuint program_{}, vertex_array_{}, vertex_buffer_{};
    std::uint64_t motion_revision_{};
    double motion_start_seconds_{-10};
    bool last_has_stage_{false};
    float last_ndc_x_{0.f}, last_ndc_y_{0.f}, last_scale_{1.f};

  public:
    explicit StubLive2DRenderer(bool headless) {
        if (headless)
            return;
        program_ = program(kStubVertexSource, kStubFragmentSource);
        const float vertices[]{-1, -1, 3, -1, -1, 3};
        glGenVertexArrays(1, &vertex_array_);
        glBindVertexArray(vertex_array_);
        glGenBuffers(1, &vertex_buffer_);
        glBindBuffer(GL_ARRAY_BUFFER, vertex_buffer_);
        glBufferData(GL_ARRAY_BUFFER, sizeof(vertices), vertices, GL_STATIC_DRAW);
        glEnableVertexAttribArray(0);
        glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, nullptr);
        glBindVertexArray(0);
    }
    ~StubLive2DRenderer() override {
        if (vertex_buffer_)
            glDeleteBuffers(1, &vertex_buffer_);
        if (vertex_array_)
            glDeleteVertexArrays(1, &vertex_array_);
        if (program_)
            glDeleteProgram(program_);
    }
    const char* backend() const override {
        return "stub";
    }
    void draw(const Frame& frame) override {
        const auto transform = stage_transform(frame, kStubStageFitRatio);
        const auto [ndc_x, ndc_y, fit_scale, scissor_x, scissor_y, scissor_width, scissor_height, scissored] =
            transform;
        last_has_stage_ = scissored;
        last_ndc_x_ = ndc_x;
        last_ndc_y_ = ndc_y;
        last_scale_ = fit_scale;
        if (!program_)
            return;
        const float blink = frame.state.auto_blink ? blink_amount(frame.elapsed_seconds) : 0.f;
        const auto& expression = frame.state.expression_id;
        const float warmth = expression == "angry" || expression == "fear" ? 1.f
                             : expression == "sad" || expression == "dumb" ? .65f
                                                                           : .1f;
        if (motion_revision_ != frame.motion_revision) {
            motion_revision_ = frame.motion_revision;
            motion_start_seconds_ = frame.elapsed_seconds;
        }
        const float motion_age_seconds = static_cast<float>(frame.elapsed_seconds - motion_start_seconds_);
        glUseProgram(program_);
        if (scissored) {
            glEnable(GL_SCISSOR_TEST);
            glScissor(scissor_x, scissor_y, scissor_width, scissor_height);
        }
        glUniform2f(glGetUniformLocation(program_, "resolution"), frame.width, frame.height);
        glUniform2f(glGetUniformLocation(program_, "stageOffset"), ndc_x, ndc_y);
        glUniform1f(glGetUniformLocation(program_, "stageScale"), fit_scale);
        glUniform1f(glGetUniformLocation(program_, "clockTime"), static_cast<float>(frame.elapsed_seconds));
        glUniform1f(glGetUniformLocation(program_, "mouth"), frame.state.mouth_open);
        glUniform1f(glGetUniformLocation(program_, "blink"), blink);
        glUniform1f(glGetUniformLocation(program_, "warmth"), warmth);
        glUniform1f(glGetUniformLocation(program_, "gesture"),
                    std::sin(motion_age_seconds * 12.f) * std::exp(-motion_age_seconds * 3.f));
        glBindVertexArray(vertex_array_);
        glDrawArrays(GL_TRIANGLES, 0, 3);
        glBindVertexArray(0);
        if (scissored)
            glDisable(GL_SCISSOR_TEST);
    }
    std::vector<HitRegion> hit_regions(int width, int height) const override {
        auto regions = stub_regions(width, height);
        if (last_has_stage_) {
            for (auto& region : regions) {
                auto map_x = [&](float nx) {
                    return 0.5f + ((nx - 0.5f) * last_scale_) + last_ndc_x_ * 0.5f;
                };
                auto map_y = [&](float ny) {
                    return 0.5f + ((ny - 0.5f) * last_scale_) - last_ndc_y_ * 0.5f;
                };
                region.left = map_x(region.left);
                region.right = map_x(region.right);
                region.top = map_y(region.top);
                region.bottom = map_y(region.bottom);
            }
        }
        return regions;
    }
};
} // 命名空间 agentluo::live2d_detail
