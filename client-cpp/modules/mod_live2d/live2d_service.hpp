#pragma once
#include "cubism_renderer.hpp"
#include "interface_config.hpp"
#include <agentluo/contracts/call.hpp>
#include <agentluo/kernel/module.hpp>
#include <mutex>
#include <thread>

namespace agentluo::live2d_detail {
class Live2DService final : public ILive2DService, public std::enable_shared_from_this<Live2DService> {
    EventBus& events_;
    ServiceRegistry& services_;
    ResourceIdentity identity_ = current_resource_identity();
    InterfaceConfig interface_;
    std::shared_ptr<IDisplayHost> host_;
    const std::thread::id owner_ = std::this_thread::get_id();
    mutable std::mutex mutex_;
    Live2DStatus state_;
    bool stopped_{true}, headless_{};
    double elapsed_seconds_{};
    std::uint64_t expression_revision_{}, motion_revision_{};
    std::unique_ptr<ILive2DRenderer> renderer_;
    std::vector<HitRegion> regions_;
    std::string simulated_area_;
    StageBoundsEvent stage_;
    static constexpr const char* kCallbackId = "live2d.main";
    void react(const Json& reactions, const std::string& state);
    void apply_expression(const std::string& name);
    void owner_only() const;
    static float normalized(float value);
    void alert(const std::string& code, const std::string& message);
    void report_degraded(const std::string& reason);
    std::string touch(float x, float y);

  public:
    Live2DService(ModuleContext& context, const agentluo::Json& config);
    ~Live2DService() override;
    void attach();
    void release() noexcept;
    void set_expression(const std::string& name) override;
    void trigger_motion(const std::string& name) override;
    void set_mouth_open(float value) override;
    void lip(float value);
    void set_transparent_background(bool value) override;
    Live2DStatus status() const override;
    std::string simulate_click(float x, float y) override;
    void agent_state(const std::string& state);
    void call_state(CallState::Status status);
    void set_stage(const StageBoundsEvent& stage);
    void draw(int width, int height, double delta_seconds);
};
} // namespace agentluo::live2d_detail
