#include "ui_controller.hpp"
#include <SDL2/SDL.h>
#include <backends/imgui_impl_opengl3.h>
#include <backends/imgui_impl_sdl2.h>
#include <ui_shell/stage_backdrop.hpp>
namespace agentluo::ui_shell {
using namespace std::chrono_literals;
constexpr const char* kCallbackId = "ui_shell";
struct GraphicsState {
    ImGuiContext* imgui_{};
    SDL_Window* window_{};
    SDL_GLContext gl_context_{};
    bool sdl_ready_{}, gl_ready_{};
    ui_shell::StageBackdropRenderer backdrop_;
};
void UiShellController::connect_host() {
    graphics_ = std::make_shared<GraphicsState>();
    host_ = require<IRenderOverlayHost>();
    init_imgui();
    const auto weak = weak_from_this();
    host_->register_sdl_event_filter(kCallbackId, [weak](const void* event) {
        if (auto gui = weak.lock())
            return gui->filter(event);
        return false;
    });
    filter_registered_ = true;
    host_->register_overlay(kCallbackId, [weak](int width_px, int height_px, double delta_seconds) {
        if (auto gui = weak.lock())
            gui->draw(width_px, height_px, delta_seconds);
    });
    overlay_registered_ = true;
    if (auto display = services_.find<IDisplayHost>()) {
        display_host_ = display;
        display_host_->register_render_layer(
            "ui_shell.backdrop", -100, [weak](int width_px, int height_px, double delta_seconds) {
                if (auto gui = weak.lock())
                    gui->draw_backdrop(width_px, height_px, delta_seconds);
            });
        backdrop_registered_ = true;
    }
}
void UiShellController::disconnect_host() {
    // 关闭后端或释放代码前，先解除所有外部回调。
    if (host_) {
        // 即使管理器在非所有者线程销毁，也必须等待此
        // 工作线程退出。显示宿主在关闭时清理其余弱引用回调。
        if (std::this_thread::get_id() == owner_) {
            if (backdrop_registered_ && display_host_)
                display_host_->unregister_render_layer("ui_shell.backdrop");
            if (overlay_registered_)
                host_->unregister_overlay(kCallbackId);
            if (filter_registered_)
                host_->unregister_sdl_event_filter(kCallbackId);
        }
    }
    overlay_registered_ = filter_registered_ = backdrop_registered_ = false;
}
void UiShellController::init_imgui() {
    auto* window = static_cast<SDL_Window*>(host_->native_sdl_window());
    auto context = host_->native_gl_context();
    graphics_->window_ = window;
    graphics_->gl_context_ = context;
    if (!window)
        return; // headless_test 中完全不调用 SDL/GL/ImGui。
    if (!context)
        throw std::runtime_error("overlay host has window without GL context");
    if (SDL_GL_MakeCurrent(window, context) != 0)
        throw std::runtime_error(SDL_GetError());
    IMGUI_CHECKVERSION();
    graphics_->imgui_ = ImGui::CreateContext();
    ImGui::SetCurrentContext(graphics_->imgui_);
    auto& input_output = ImGui::GetIO();
    input_output.IniFilename = nullptr;
    input_output.LogFilename = nullptr;
    shell_->initialize_graphics();
    if (!(graphics_->sdl_ready_ = ImGui_ImplSDL2_InitForOpenGL(window, context)))
        throw std::runtime_error("ImGui SDL2 init failed");
    if (!(graphics_->gl_ready_ = ImGui_ImplOpenGL3_Init("#version 300 es")))
        throw std::runtime_error("ImGui GLES3 init failed");
    update([](Json& snapshot) {
        snapshot["headless"] = false;
    });
}
void UiShellController::shutdown_graphics() {
    std::lock_guard graphics_lock(graphics_mutex_);
    if (graphics_ && graphics_->imgui_) {
        ImGui::SetCurrentContext(graphics_->imgui_);
        // 仅当本线程确实拥有上下文时才可调用 GL。
        const bool current = graphics_->window_ && graphics_->gl_context_ &&
                             SDL_GL_MakeCurrent(graphics_->window_, graphics_->gl_context_) == 0;
        if (current)
            graphics_->backdrop_.destroy();
        if (graphics_->gl_ready_ && current)
            ImGui_ImplOpenGL3_Shutdown();
        if (graphics_->sdl_ready_)
            ImGui_ImplSDL2_Shutdown();
        graphics_->gl_ready_ = graphics_->sdl_ready_ = false;
        ImGui::DestroyContext(graphics_->imgui_);
        graphics_->imgui_ = nullptr;
    }
    graphics_.reset();
    display_host_.reset();
    host_.reset();
    update([](Json& snapshot) {
        snapshot["pending"] = 0;
        snapshot["busy"] = false;
        snapshot["recording"] = false;
    });
}
bool UiShellController::filter(const void* event) {
    std::lock_guard graphics_lock(graphics_mutex_);
    owner_only();
    if (stopping_)
        return false;
    update([](Json& snapshot) {
        snapshot["filter_events"] = snapshot["filter_events"].get<std::uint64_t>() + 1;
    });
    if (!graphics_->imgui_)
        return false;
    const auto* sdl_event = static_cast<const SDL_Event*>(event);
    ImGui::SetCurrentContext(graphics_->imgui_);
    ImGui_ImplSDL2_ProcessEvent(sdl_event);
    switch (sdl_event->type) {
    case SDL_MOUSEBUTTONDOWN:
    case SDL_MOUSEBUTTONUP:
    case SDL_MOUSEMOTION:
    case SDL_MOUSEWHEEL:
    case SDL_FINGERDOWN:
    case SDL_FINGERUP:
    case SDL_FINGERMOTION:
        return ImGui::GetIO().WantCaptureMouse;
    case SDL_KEYDOWN:
    case SDL_KEYUP:
    case SDL_TEXTINPUT:
    case SDL_TEXTEDITING:
        return ImGui::GetIO().WantCaptureKeyboard;
    default:
        return false;
    }
}
void UiShellController::draw_backdrop(int width, int height, double seconds) {
    std::lock_guard graphics_lock(graphics_mutex_);
    owner_only();
    if (stopping_ || !shell_)
        return;
    shell_->begin_layout(width, height, seconds);
    if (!graphics_->imgui_)
        return;
    bool transparent = false;
    if (display_host_)
        transparent = display_host_->is_transparent();
    auto stage = shell_->stage_bounds();
    if (stage.width <= 1.f || stage.height <= 1.f)
        stage = shell_->compute_stage_bounds(width, height);
    graphics_->backdrop_.draw(
        width, height, transparent, shell_->current_theme(), shell_->current_theme_tokens(), stage);
}
void UiShellController::draw(int width, int height, double delta_seconds) {
    std::lock_guard graphics_lock(graphics_mutex_);
    owner_only();
    if (stopping_)
        return;
    collect_bridge_results();
    refresh_status();
    update([&](Json& snapshot) {
        snapshot["overlay_frames"] = snapshot["overlay_frames"].get<std::uint64_t>() + 1;
        snapshot["width"] = width;
        snapshot["height"] = height;
        snapshot["dt"] = delta_seconds;
    });
    if (!graphics_->imgui_) {
        shell_->render_frame(width, height, delta_seconds);
        return;
    }
    ImGui::SetCurrentContext(graphics_->imgui_);
    ImGui_ImplOpenGL3_NewFrame();
    ImGui_ImplSDL2_NewFrame();
    ImGui::NewFrame();
    try {
        shell_->render_frame(width, height, delta_seconds);
    } catch (const std::exception& error) {
        update([&](Json& snapshot) {
            snapshot["last_error"] = error.what();
        });
    }
    // 即使提供方的畸形载荷抛出异常，shell RAII 也会配平窗口/子窗口/弹窗；
    // 始终在下次 NewFrame 前完成当前帧。
    ImGui::Render();
    ImGui_ImplOpenGL3_RenderDrawData(ImGui::GetDrawData());
}
} // namespace agentluo::ui_shell
