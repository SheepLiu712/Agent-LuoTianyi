/**
 * 依赖模块内快照桥接与声明式组件，显示传感器读数并提交由网关确认的设备开关请求。
 */
#include <agentluo/contracts/ui_shell.hpp>
#include <agentluo/contracts/ui_layout.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/contracts/json.hpp>
#include <string>
#include <utility>
#include "builtin_plugins.hpp"

namespace agentluo::ui_shell::builtin {
void register_sensors(IUiShellService& shell, Bridge bridge) {
    auto plugin =
        descriptor(bridge, "builtin.sensors", "环境与家居", UiSlot::DockDrawer, 40, {"agentluo.local_ipc.v1"});
    plugin.icon = "sensors";
    // SensorEvent 会复制到桥接快照中，不受可见性影响。
    // 即使此抽屉隐藏，UiShellCore 仍在同一总线上消费 lux。
    plugin.schema_provider = [bridge] {
        const auto sensor_snapshot = bridge->snapshot().value("sensors", Json::object());
        Json metrics = Json::array();
        for (const auto& [kind, label, key, unit] : {std::tuple{"temperature", "温度", "celsius", " °C"},
                                                     {"humidity", "湿度", "percent", " %"},
                                                     {"light", "光照", "lux", " lux"},
                                                     {"presence", "人体存在", "present", ""}}) {
            const auto value = sensor_snapshot.value(kind, Json::object());
            metrics.push_back({{"id", kind},
                               {"label", label},
                               {"value", value.contains(key) ? value[key].dump() + unit : "等待传感器"}});
        }
        Json switches = Json::array();
        const auto gateway = sensor_snapshot.value("gateway", Json::object());
        for (const auto& [id, name] : {std::pair{"desk_light", "书台灯"},
                                       {"air_conditioner", "空调"},
                                       {"curtain", "窗帘"},
                                       {"power_strip", "排插"}}) {
            const auto device = gateway.value(id, Json::object());
            switches.push_back({{"id", id},
                                {"label", device.value("name", std::string(name))},
                                {"on", device.value("on", false)},
                                {"sub", "状态由网关回报"},
                                {"action", "sensors.switch"}});
        }
        return Json{{"blocks",
                     Json::array({Json{{"type", "metrics_grid"}, {"items", metrics}},
                                  Json{{"type", "section"}, {"text", "智能家电网关"}},
                                  Json{{"type", "switch_grid"}, {"items", switches}}})}};
    };
    shell.register_plugin(std::move(plugin));
}
} // 命名空间 agentluo::ui_shell::builtin
