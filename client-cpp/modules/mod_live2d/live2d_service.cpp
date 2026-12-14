#include "live2d_service.hpp"
#include "stub_renderer.hpp"
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/kernel/kernel_events.hpp>

namespace agentluo::live2d_detail {
constexpr float kLipHistoryWeight = 0.7f;
constexpr float kLipInputWeight = 0.3f;
void Live2DService::owner_only() const {
    if (std::this_thread::get_id() != owner_)
        throw std::logic_error("Live2D render/input operations require the owner thread");
}

float Live2DService::normalized(float value) {
    return std::isfinite(value) ? std::clamp(value, 0.f, 1.f) : 0.f;
}

void Live2DService::alert(const std::string& code, const std::string& message) {
    ResourceScope scope(identity_);
    events_.publish(SystemAlertEvent{"warning", code, message});
}

void Live2DService::report_degraded(const std::string& reason) {
    {
        std::lock_guard lock(mutex_);
        state_.degraded = true;
        state_.degraded_reason = reason;
    }
    ResourceScope scope(identity_);
    events_.publish(ModuleDegradedEvent{"live2d", {}, reason});
}

std::string Live2DService::touch(float x, float y) {
    if (!std::isfinite(x) || !std::isfinite(y) || x < 0 || x > 1 || y < 0 || y > 1)
        return {};
    std::string area, motion;
    {
        std::lock_guard lock(mutex_);
        if (stopped_)
            return {};
        for (const auto& region : regions_)
            if (region.contains(x, y)) {
                area = region.area;
                break;
            }
        if (area.empty())
            return {};
        motion = interface_.motions.value(area, "Tap" + area);
        state_.last_motion = motion;
        ++motion_revision_;
    }
    ResourceScope scope(identity_);
    events_.publish(TouchEvent{area, motion, x, y});
    // 每次调用重新查找软依赖，避免跨调用或热卸载保留引用。
    if (auto chat = services_.find<IChatService>()) {
        try {
            chat->send_touch(area);
        } catch (const std::exception& error) {
            alert("LIVE2D_TOUCH_SEND", error.what());
        }
    }
    return area;
}

Live2DService::Live2DService(ModuleContext& context, const agentluo::Json& config)
    : events_(context.event_bus()), services_(context.services()), interface_(config),
      host_(context.services().find<IDisplayHost>()) {
    if (!host_)
        throw std::runtime_error("display host unavailable");
    const auto capabilities = host_->capabilities();
    headless_ = capabilities.headless_test || capabilities.backend == DisplayBackendType::Headless;
    if (!headless_ && !capabilities.supports_gles3)
        throw std::runtime_error("Live2D requires GLES3 display capability");
    auto [width, height] = host_->drawable_size();
    std::string reason;
    renderer_ = make_renderer(headless_,
                              config.value("model_path", std::string{}),
                              interface_.meshes,
                              &reason,
                              TextureBudget(config),
                              width,
                              height,
                              AssetLimits(config));
    state_.backend = renderer_->backend();
    state_.transparent = host_->is_transparent();
    if (width > 0 && height > 0)
        regions_ = renderer_->hit_regions(width, height);
    state_.degraded = state_.backend == "stub";
    state_.degraded_reason = std::move(reason);
    stopped_ = false;
}

Live2DService::~Live2DService() {
    release();
}

void Live2DService::attach() {
    owner_only();
    const auto weak = weak_from_this();
    host_->register_render_layer(kCallbackId, 10, [weak](int width, int height, double delta_seconds) {
        if (auto service = weak.lock())
            service->draw(width, height, delta_seconds);
    });
    host_->register_input_listener(kCallbackId, 0, [weak](const DisplayInputEvent& event) {
        if (event.kind != DisplayInputEvent::Kind::PointerDown || event.button != 1)
            return false;
        if (auto service = weak.lock()) {
            service->simulated_area_ = service->touch(event.norm_x, event.norm_y);
            return !service->simulated_area_.empty();
        }
        return false;
    });
    const auto state = status();
    if (state.degraded)
        report_degraded(state.degraded_reason);
}

void Live2DService::release() noexcept {
    {
        std::lock_guard lock(mutex_);
        if (stopped_)
            return;
        stopped_ = true;
    }
    if (host_) {
        try {
            host_->unregister_input_listener(kCallbackId);
            host_->unregister_render_layer(kCallbackId);
        } catch (...) {
        } // 生命周期所有者清理还会注销遗留的弱引用回调。
    }
    renderer_.reset();
    {
        std::lock_guard lock(mutex_);
        host_.reset();
    }
}

void Live2DService::set_expression(const std::string& name) {
    std::lock_guard lock(mutex_);
    if (stopped_)
        return;
    apply_expression(name);
}

void Live2DService::apply_expression(const std::string& name) {
    state_.expression_id = interface_.expressions.value(name, name);
    state_.auto_blink = state_.expression_id != "dumb";
    const float mouth = interface_.mouths.value(state_.expression_id, -1.f);
    // -1 表示不覆盖表情；保留当前口型同步值。
    if (mouth >= 0)
        state_.mouth_open = normalized(mouth);
    ++expression_revision_;
}

void Live2DService::trigger_motion(const std::string& name) {
    std::lock_guard lock(mutex_);
    if (stopped_)
        return;
    state_.last_motion = name;
    ++motion_revision_;
}

void Live2DService::set_mouth_open(float value) {
    std::lock_guard lock(mutex_);
    if (!stopped_)
        state_.mouth_open = normalized(value);
}

void Live2DService::lip(float value) {
    std::lock_guard lock(mutex_);
    if (stopped_)
        return;
    value = normalized(value);
    state_.mouth_open = value == 0 ? 0 : state_.mouth_open * kLipHistoryWeight + value * kLipInputWeight;
}

void Live2DService::set_transparent_background(bool value) {
    std::lock_guard lock(mutex_);
    if (!stopped_ && host_) {
        host_->set_transparent(value);
        state_.transparent = value;
    }
}

Live2DStatus Live2DService::status() const {
    std::lock_guard lock(mutex_);
    auto state = state_;
    if (host_)
        state.transparent = host_->is_transparent();
    return state;
}

std::string Live2DService::simulate_click(float x, float y) {
    owner_only();
    std::shared_ptr<IDisplayHost> host;
    {
        std::lock_guard lock(mutex_);
        if (stopped_)
            return {};
        host = host_;
    }
    simulated_area_.clear();
    if (host)
        host->simulate_pointer_down(x, y);
    return simulated_area_;
}

void Live2DService::react(const Json& reactions, const std::string& state) {
    const auto reaction = reactions.find(state);
    if (reaction == reactions.end())
        return;
    std::lock_guard lock(mutex_);
    if (stopped_)
        return;
    if (reaction->contains("expression")) {
        state_.mouth_open = 0;
        apply_expression(reaction->at("expression").get_ref<const std::string&>());
    }
    if (reaction->contains("motion")) {
        state_.last_motion = reaction->at("motion").get<std::string>();
        ++motion_revision_;
    }
}

void Live2DService::agent_state(const std::string& state) {
    react(interface_.agent_reactions, state);
}

void Live2DService::call_state(CallState::Status status) {
    switch (status) {
    case CallState::Ringing:
        return react(interface_.call_reactions, "ringing");
    case CallState::Active:
        return react(interface_.call_reactions, "active");
    case CallState::Ended:
        return react(interface_.call_reactions, "ended");
    default:
        return;
    }
}

void Live2DService::set_stage(const StageBoundsEvent& stage) {
    std::lock_guard lock(mutex_);
    if (stopped_)
        return;
    if (stage.width <= 0 || stage.height <= 0) {
        stage_ = {};
        return;
    }
    if (stage.x >= 0 && stage.y >= 0 && stage.x + stage.width <= stage.drawable_width &&
        stage.y + stage.height <= stage.drawable_height && stage.stage_scale > 0 && stage.stage_scale <= 4 &&
        std::isfinite(stage.stage_offset_x) && std::isfinite(stage.stage_offset_y))
        stage_ = stage;
}

void Live2DService::draw(int width, int height, double delta_seconds) {
    owner_only();
    Frame frame;
    {
        std::lock_guard lock(mutex_);
        if (stopped_)
            return;
        elapsed_seconds_ += delta_seconds;
        state_.transparent = host_->is_transparent();
        frame = {state_, elapsed_seconds_, delta_seconds, width, height, expression_revision_, motion_revision_};
        if (stage_.drawable_width == width && stage_.drawable_height == height)
            frame.stage = stage_;
    }
    try {
        renderer_->draw(frame);
    } catch (const std::exception& error) {
        if (frame.state.backend != "cubism5")
            throw;
        alert("LIVE2D_RENDER_FALLBACK", error.what());
        report_degraded(dynamic_cast<const MaskBudgetError*>(&error) ? "mask_budget_exceeded" : "cubism_render_failed");
        // 若构造降级后端失败，保留当前有效渲染器。
        auto fallback = std::make_unique<StubLive2DRenderer>(headless_);
        renderer_ = std::move(fallback);
        {
            std::lock_guard lock(mutex_);
            state_.backend = renderer_->backend();
        }
        if (!headless_) {
            glBindFramebuffer(GL_FRAMEBUFFER, 0);
            glViewport(0, 0, width, height);
            glDisable(GL_CULL_FACE);
            glBlendFuncSeparate(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
        }
        renderer_->draw(frame);
    }
    {
        std::lock_guard lock(mutex_);
        regions_ = renderer_->hit_regions(width, height);
        // Match hit areas to the scissor of the last completed frame.
        const auto& stage = frame.stage;
        if (stage.width > 0 && stage.height > 0) {
            for (auto& region : regions_) {
                region.left = std::max(region.left, stage.x / width);
                region.top = std::max(region.top, stage.y / height);
                region.right = std::min(region.right, (stage.x + stage.width) / width);
                region.bottom = std::min(region.bottom, (stage.y + stage.height) / height);
            }
        }
        ++state_.rendered_frames;
    }
}
} // namespace agentluo::live2d_detail
