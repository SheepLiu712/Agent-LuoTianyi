/**
 * 依赖 CPU ImGui、UI shell 与插件模块，将代表性界面帧栅格化为 PPM 图像供离屏核验。
 */
// 用于 UI 核验的 CPU 栅格化器：将 shell 帧渲染到 PPM 文件，
// 无需 GPU、SDL 窗口或显示服务器即可检查布局。
// cmake --preset tspi3m-dev -DAGENTLUO_BUILD_TOOLS=ON
// cmake --build --preset tspi3m-dev --target ui_render_shots
// build/tspi3m-dev/ui_render_shots build/tspi3m-dev/shots
#include "../modules/mod_debug_panel/panel_schema.hpp"
#include "../modules/mod_pairing/qr.hpp"
#include "builtin_plugins.hpp"
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/call.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/dynamics.hpp>
#include <agentluo/contracts/json.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/kernel/logger.hpp>
#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <imgui.h>
#include <string>
#include <system_error>
#include <ui_shell/shell_core.hpp>
#include <ui_shell/theme.hpp>
#include <vector>

using namespace agentluo;
using namespace agentluo::ui_shell;

template <class T> struct Marker {
    static constexpr auto kServiceId = T::kServiceId;
};

namespace {
struct Frame {
    int width{}, height{};
    std::vector<unsigned char> pixels;
    Frame(int w, int h) : width(w), height(h), pixels(static_cast<std::size_t>(w) * h * 3, 0) {
    }
    void blend(int x, int y, const unsigned char* rgba, float alpha) {
        if (x < 0 || y < 0 || x >= width || y >= height)
            return;
        const auto at = (static_cast<std::size_t>(y) * width + x) * 3;
        for (int c = 0; c < 3; ++c)
            pixels[at + c] = static_cast<unsigned char>(pixels[at + c] * (1.f - alpha) + rgba[c] * alpha);
    }
    bool save(const std::string& path) const {
        std::ofstream out(path, std::ios::binary);
        if (!out)
            return false;
        out << "P6\n" << width << " " << height << "\n255\n";
        out.write(reinterpret_cast<const char*>(pixels.data()), static_cast<std::streamsize>(pixels.size()));
        out.close();
        return !out.fail();
    }
};

// 通过简单扫描线填充栅格化 ImDrawData；足以检查布局、
// 间距与颜色，但不能替代 GPU 渲染。
void rasterize(Frame& frame, const ImDrawData* data, const unsigned char* atlas, int atlas_width, int atlas_height) {
    const auto scale = ImVec2(data->FramebufferScale.x, data->FramebufferScale.y);
    for (int list = 0; list < data->CmdListsCount; ++list) {
        const ImDrawList* draw = data->CmdLists[list];
        const ImDrawVert* verts = draw->VtxBuffer.Data;
        const ImDrawIdx* indices = draw->IdxBuffer.Data;
        for (int cmd_index = 0; cmd_index < draw->CmdBuffer.Size; ++cmd_index) {
            const ImDrawCmd& cmd = draw->CmdBuffer[cmd_index];
            if (cmd.UserCallback)
                continue;
            const auto clip_min = ImVec2((cmd.ClipRect.x - data->DisplayPos.x) * scale.x,
                                         (cmd.ClipRect.y - data->DisplayPos.y) * scale.y);
            const auto clip_max = ImVec2((cmd.ClipRect.z - data->DisplayPos.x) * scale.x,
                                         (cmd.ClipRect.w - data->DisplayPos.y) * scale.y);
            for (unsigned int i = 0; i < cmd.ElemCount; i += 3) {
                const auto& a = verts[indices[cmd.IdxOffset + i]];
                const auto& b = verts[indices[cmd.IdxOffset + i + 1]];
                const auto& c = verts[indices[cmd.IdxOffset + i + 2]];
                const float min_x = std::max(clip_min.x, std::min({a.pos.x, b.pos.x, c.pos.x}) * scale.x);
                const float max_x = std::min(clip_max.x, std::max({a.pos.x, b.pos.x, c.pos.x}) * scale.x);
                const float min_y = std::max(clip_min.y, std::min({a.pos.y, b.pos.y, c.pos.y}) * scale.y);
                const float max_y = std::min(clip_max.y, std::max({a.pos.y, b.pos.y, c.pos.y}) * scale.y);
                const float area =
                    (b.pos.x - a.pos.x) * (c.pos.y - a.pos.y) - (c.pos.x - a.pos.x) * (b.pos.y - a.pos.y);
                if (std::fabs(area) < 1e-6f)
                    continue;
                unsigned char color[4];
                const ImU32 packed = a.col;
                color[0] = (packed >> 0) & 0xFF;
                color[1] = (packed >> 8) & 0xFF;
                color[2] = (packed >> 16) & 0xFF;
                color[3] = (packed >> 24) & 0xFF;
                const bool textured = cmd.TexRef.GetTexID() != 0;
                for (int y = int(min_y); y < int(max_y); ++y) {
                    for (int x = int(min_x); x < int(max_x); ++x) {
                        const float px = x + 0.5f, py = y + 0.5f;
                        const float w0 =
                            ((b.pos.x - a.pos.x) * (py - a.pos.y) - (px - a.pos.x) * (b.pos.y - a.pos.y)) / area;
                        const float w1 =
                            ((c.pos.x - b.pos.x) * (py - b.pos.y) - (px - b.pos.x) * (c.pos.y - b.pos.y)) / area;
                        const float w2 =
                            ((a.pos.x - c.pos.x) * (py - c.pos.y) - (px - c.pos.x) * (a.pos.y - c.pos.y)) / area;
                        if (w0 < 0 || w1 < 0 || w2 < 0)
                            continue;
                        float alpha = color[3] / 255.f;
                        if (textured) {
                            // 字体图集采样：字形覆盖率调制顶点颜色。
                            const float u = (w1 * a.uv.x + w2 * b.uv.x + w0 * c.uv.x) * atlas_width;
                            const float v = (w1 * a.uv.y + w2 * b.uv.y + w0 * c.uv.y) * atlas_height;
                            const int tx = std::clamp(int(u), 0, atlas_width - 1),
                                      ty = std::clamp(int(v), 0, atlas_height - 1);
                            const unsigned char* texel = atlas + (static_cast<std::size_t>(ty) * atlas_width + tx) * 4;
                            alpha *= texel[3] / 255.f;
                        }
                        frame.blend(x, y, color, alpha);
                    }
                }
            }
        }
    }
}
}

int main(int argc, char** argv) {
    const std::string dir = argc > 1 ? argv[1] : "/tmp/ui_shots_out";
    std::error_code error;
    std::filesystem::create_directories(dir, error);
    if (error) {
        std::fprintf(stderr, "Cannot create %s: %s\n", dir.c_str(), error.message().c_str());
        return 1;
    }
    ResourceScope scope({"ui-shots", {}});
    ServiceRegistry services;
    EventBus events;
    services.register_service<Marker<IChatService>>(std::make_shared<Marker<IChatService>>());
    services.register_service<Marker<ICallService>>(std::make_shared<Marker<ICallService>>());
    services.register_service<Marker<IDynamicsService>>(std::make_shared<Marker<IDynamicsService>>());
    services.register_service<Marker<IAuthService>>(std::make_shared<Marker<IAuthService>>());
    services.register_service<ILocalIpcService>(std::make_shared<ILocalIpcService>());
    RuntimePaths paths;
    paths.config_dir = "config";
    UiShellCore shell(services, events, paths);

    Json state = {
        {"chat_ready", true},
        {"user_id", "天依的小主人"},
        {"agent_state", "idle"},
        {"messages",
         Json::array({{{"role", "user"}, {"uuid", "u1"}, {"text", "今天有点累"}},
                      {{"role", "assistant"},
                       {"uuid", "a1"},
                       {"text", "辛苦啦，先歇一会儿。我把窗户关上，再泡一杯热茶。要不要我明早七点叫你起床？"}},
                      {{"role", "user"}, {"uuid", "u2"}, {"text", "好"}},
                      {{"role", "assistant"}, {"uuid", "a2"}, {"text", "那就这么说定啦，早点休息。"}}})},
        {"unread_count", 2},
        {"sensors",
         {{"temperature", {{"celsius", 23.5}}},
          {"humidity", {{"percent", 46}}},
          {"gateway", {{"desk_light", {{"name", "书桌灯"}, {"on", true}}}}}}},
        {"live2d", {{"mouth", 0.6}}}};
    auto bridge = std::make_shared<builtin::UiAppBridge>();
    bridge->snapshot = [&] {
        return state;
    };
    bridge->has_service = [](const auto&) {
        return true;
    };
    bridge->submit = [](const auto&, const auto&) {
    };
    bridge->layout = [&] {
        return shell.export_layout_config();
    };
    bridge->plugins = [&] {
        return shell.list_plugins();
    };
    bridge->theme = [&] {
        return shell.current_theme();
    };
    builtin::register_all(shell, bridge);

    auto* context = ImGui::CreateContext();
    auto& io = ImGui::GetIO();
    io.IniFilename = nullptr;
    io.LogFilename = nullptr;
    ImFontConfig font_config;
    font_config.Flags |= ImFontFlags_NoLoadError;
    // 默认 ImGui 字体没有 CJK 字形；探测与 shell 相同的候选字体。
    const char* candidates[] = {"/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
                                "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
                                "/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc",
                                "/usr/share/fonts/truetype/noto/NotoSansCJK-Regular.ttc"};
    bool loaded = false;
    for (const char* path : candidates)
        if (io.Fonts->AddFontFromFileTTF(path, 18.f, &font_config, io.Fonts->GetGlyphRangesChineseFull())) {
            loaded = true;
            break;
        }
    if (!loaded)
        io.Fonts->AddFontDefault();
    unsigned char* atlas{};
    int atlas_w{}, atlas_h{};
    io.Fonts->GetTexDataAsRGBA32(&atlas, &atlas_w, &atlas_h);
    io.Fonts->SetTexID(1);

    bool write_failed = false;
    const auto shoot = [&](const std::string& name, int w, int h, int frames = 6) {
        if (write_failed)
            return;
        io.DisplaySize = ImVec2(float(w), float(h));
        io.DeltaTime = 0.25f;
        Frame frame(w, h);
        for (int i = 0; i < frames; ++i) {
            ImGui::NewFrame();
            shell.render_frame(w, h, 0.25);
            ImGui::Render();
            // 仅绘制最后一帧。累积帧会将过期的
            // 动画中间几何形状固化到图像中，看起来像被裁切。
            if (i == frames - 1) {
                io.Fonts->GetTexDataAsRGBA32(&atlas, &atlas_w, &atlas_h);
                const UiTheme theme{shell.current_theme(), shell.current_theme_tokens()};
                const auto stage = shell.stage_bounds();
                const auto rgb = [](ImVec4 color) { return std::array{color.x, color.y, color.z}; };
                const auto bg = rgb(theme.color("win_bg"));
                const auto inner = rgb(theme.backdrop("inner")), outer = rgb(theme.backdrop("outer"));
                for (int y = 0; y < h; ++y)
                    for (int x = 0; x < w; ++x) {
                        const float u = (x - stage.x) / stage.width, v = (y - stage.y) / stage.height;
                        const float t = std::min(1.f, 2 * std::hypot(u - 0.5f, v - 0.35f));
                        for (int c = 0; c < 3; ++c)
                            frame.pixels[(y * w + x) * 3 + c] = static_cast<unsigned char>(
                                255 * (u < 0 || u > 1 || v < 0 || v > 1 ? bg[c] : std::lerp(inner[c], outer[c], t)));
                    }
                rasterize(frame, ImGui::GetDrawData(), atlas, atlas_w, atlas_h);
            }
        }
        const auto path = dir + "/" + name + ".ppm";
        if (!frame.save(path)) {
            std::fprintf(stderr, "Cannot write %s\n", path.c_str());
            write_failed = true;
            return;
        }
        std::printf("wrote %s.ppm (%dx%d)\n", name.c_str(), w, h);
    };

    shell.apply_layout_preset("voice");
    const std::string url = "http://192.168.1.42:8721";
    const auto matrix = pairing_detail::QrEncoder{}.encode(url);
    state["pairing"] = {{"url", url},
                        {"code", "042681"},
                        {"paired", false},
                        {"code_expires_in", 270},
                        {"qr_size", matrix.size},
                        {"qr_matrix", matrix.rows}};
    state["user_id"] = "登录";
    state["logged_in"] = false;
    shoot("voice_pairing_light", 1024, 768);
    shell.set_theme("dark_moonlight");
    shoot("voice_pairing_dark", 800, 1280);
    shell.set_theme("light_tianyi");
    state["user_id"] = "天依的小主人";
    state["logged_in"] = true;
    shoot("voice_landscape_light", 1024, 768);
    shoot("voice_portrait_light", 800, 1280);
    shell.set_theme("dark_moonlight");
    shoot("voice_landscape_dark", 1024, 768);
    state["agent_state"] = "listening";
    shoot("voice_listening_dark", 1024, 768);
    state["agent_state"] = "speaking";
    shoot("voice_speaking_dark", 1024, 768);
    shell.apply_layout_config({{"layout", {{"layout_mode", "rail"}, {"navigation", "dock"}}}});
    shell.set_theme("light_tianyi");
    shell.set_plugin_visible("builtin.chat", true);
    shell.open_drawer("builtin.chat");
    shoot("rail_chat_light", 1024, 768, 10);
    shell.close_drawer();
    state["user_id"] = "登录";
    state["logged_in"] = false;
    shell.set_plugin_visible("builtin.auth", true);
    shoot("rail_pairing_light", 1024, 768);
    shell.set_plugin_visible("builtin.auth", false);
    auto panel = builtin::descriptor(bridge, "builtin.kernel_mgr", "内核与布局", UiSlot::DockDrawer, 90);
    panel.schema_provider = [&] {
        return panel_schema(shell, false, Json::array(), {}, {});
    };
    shell.register_plugin(std::move(panel));
    shell.set_plugin_visible("builtin.kernel_mgr", true);
    shell.open_drawer("builtin.kernel_mgr");
    shoot("rail_maintenance_locked", 1024, 768, 10);
    ImGui::DestroyContext(context);
    shell.shutdown();
    return write_failed ? 1 : 0;
}
