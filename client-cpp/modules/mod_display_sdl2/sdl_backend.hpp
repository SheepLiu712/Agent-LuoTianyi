/**
 * 依赖：SDL2 与 GLES；功能：管理窗口和 EGL 上下文，保持创建参数及显式销毁顺序。
 */
#pragma once
#include <agentluo/contracts/json.hpp>
#include <stdexcept>
#include <string>
#include <utility>
#include <GLES3/gl3.h>
#include <SDL2/SDL.h>

namespace agentluo::display {
inline constexpr int kGlesMajorVersion = 3;
inline constexpr int kGlesMinorVersion = 2;
inline constexpr int kColorChannelBits = 8;
class SdlWindowBackend {
    SDL_Window* window_{};
    SDL_GLContext context_{};
    bool video_initialized_{};

  public:
    void open(const Json& config, int& width, int& height) {
        SDL_SetHint(SDL_HINT_VIDEO_X11_NET_WM_BYPASS_COMPOSITOR, "0");
        SDL_SetHint("SDL_VIDEO_X11_FORCE_EGL", "1");
#ifdef SDL_HINT_VIDEO_EGL_ALLOW_TRANSPARENCY
        SDL_SetHint(SDL_HINT_VIDEO_EGL_ALLOW_TRANSPARENCY, "1");
#endif
        if (SDL_InitSubSystem(SDL_INIT_VIDEO) != 0)
            throw std::runtime_error(SDL_GetError());
        video_initialized_ = true;
        const std::pair<SDL_GLattr, int> attributes[]{{SDL_GL_CONTEXT_PROFILE_MASK, SDL_GL_CONTEXT_PROFILE_ES},
                                                      {SDL_GL_CONTEXT_MAJOR_VERSION, kGlesMajorVersion},
                                                      {SDL_GL_CONTEXT_MINOR_VERSION, kGlesMinorVersion},
                                                      {SDL_GL_CONTEXT_EGL, 1},
                                                      {SDL_GL_RED_SIZE, kColorChannelBits},
                                                      {SDL_GL_GREEN_SIZE, kColorChannelBits},
                                                      {SDL_GL_BLUE_SIZE, kColorChannelBits},
                                                      {SDL_GL_ALPHA_SIZE, kColorChannelBits},
                                                      {SDL_GL_DOUBLEBUFFER, 1}};
        for (auto [key, value] : attributes)
            if (SDL_GL_SetAttribute(key, value) != 0)
                throw std::runtime_error(SDL_GetError());
        Uint32 flags = SDL_WINDOW_OPENGL | SDL_WINDOW_RESIZABLE | SDL_WINDOW_ALLOW_HIGHDPI;
        if (config.value("borderless", false))
            flags |= SDL_WINDOW_BORDERLESS;
        if (config.value("always_on_top", false))
            flags |= SDL_WINDOW_ALWAYS_ON_TOP;
        const auto title = config.value("title", std::string("Agent LuoTianyi"));
        window_ = SDL_CreateWindow(title.c_str(), SDL_WINDOWPOS_CENTERED, SDL_WINDOWPOS_CENTERED, width, height, flags);
        if (!window_)
            throw std::runtime_error(SDL_GetError());
        context_ = SDL_GL_CreateContext(window_);
        if (!context_ || SDL_GL_MakeCurrent(window_, context_) != 0)
            throw std::runtime_error(SDL_GetError());
        GLint major{}, minor{};
        glGetIntegerv(GL_MAJOR_VERSION, &major);
        glGetIntegerv(GL_MINOR_VERSION, &minor);
        if (major < kGlesMajorVersion || (major == kGlesMajorVersion && minor < kGlesMinorVersion))
            throw std::runtime_error("OpenGL ES 3.2 is required");
        int alpha{};
        SDL_GL_GetAttribute(SDL_GL_ALPHA_SIZE, &alpha);
        if (alpha < kColorChannelBits)
            throw std::runtime_error("RGBA8888 EGL window unavailable");
        SDL_GL_SetSwapInterval(1);
        SDL_GL_GetDrawableSize(window_, &width, &height);
    }
    SDL_Window* window() const {
        return window_;
    }
    SDL_GLContext context() const {
        return context_;
    }
    void release() noexcept {
        if (context_) {
            SDL_GL_DeleteContext(context_);
            context_ = nullptr;
        }
        if (window_) {
            SDL_DestroyWindow(window_);
            window_ = nullptr;
        }
        if (video_initialized_) {
            SDL_QuitSubSystem(SDL_INIT_VIDEO);
            video_initialized_ = false;
        }
    }
};
} // 命名空间 agentluo::display
