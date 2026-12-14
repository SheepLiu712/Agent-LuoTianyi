#pragma once
#include <SDL2/SDL.h>
#include <agentluo/contracts/display_input.hpp>
#include <optional>

namespace agentluo::display {
bool is_activity(const SDL_Event& event);
std::optional<TouchContactEvent> contact_event(const SDL_Event& event, int width, int height, bool captured);
std::optional<DisplayInputEvent> translate(const SDL_Event& event, SDL_Window* window, int width, int height);
} // namespace agentluo::display
