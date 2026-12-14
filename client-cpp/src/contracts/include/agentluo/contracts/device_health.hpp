#pragma once
#include <agentluo/contracts/json.hpp>
#include <cstdint>
#include <string>
#include <vector>

namespace agentluo {
struct DeviceHealthSnapshot {
    std::uint64_t mem_total_kib{}, mem_available_kib{}, swap_total_kib{}, swap_free_kib{};
    bool has_ram{false};
    // 没有可用且递增的一对有效 CPU 计数器时为 -1。
    double cpu_usage_percent{-1.0};
    std::uint64_t disk_total_bytes{}, disk_available_bytes{};
    std::string disk_path;
    bool has_disk{false};
    double soc_temp_celsius{-1000.0};
    bool has_temp{false};
    std::string temp_source;
    double ambient_lux{-1.0};
    bool has_ambient_light{false};
    bool on_ac_power{false};
    double battery_percent{-1.0};
    std::string battery_status{"Unknown"};
    bool has_power_supply{false};
    std::vector<std::string> network_interfaces_up;
    bool alsa_devices_present{false};
    int alsa_card_count{0};
    bool budget_exceeded{false};
    std::vector<std::string> alerts;
};

struct ResourceBudgetAlertEvent {
    static constexpr const char* kEventId = "agentluo.device_health.alert.v1";
    std::vector<std::string> alerts;
    DeviceHealthSnapshot snapshot;
};

class IDeviceHealthService {
  public:
    static constexpr const char* kServiceId = "agentluo.device_health.v1";
    virtual ~IDeviceHealthService() = default;
    virtual DeviceHealthSnapshot snapshot() = 0;
    virtual Json snapshot_json() = 0;
    virtual Json budget_config() const = 0;
};

NLOHMANN_DEFINE_TYPE_NON_INTRUSIVE(DeviceHealthSnapshot,
                                   mem_total_kib,
                                   mem_available_kib,
                                   swap_total_kib,
                                   swap_free_kib,
                                   has_ram,
                                   cpu_usage_percent,
                                   disk_total_bytes,
                                   disk_available_bytes,
                                   disk_path,
                                   has_disk,
                                   soc_temp_celsius,
                                   has_temp,
                                   temp_source,
                                   ambient_lux,
                                   has_ambient_light,
                                   on_ac_power,
                                   battery_percent,
                                   battery_status,
                                   has_power_supply,
                                   network_interfaces_up,
                                   alsa_devices_present,
                                   alsa_card_count,
                                   budget_exceeded,
                                   alerts)
}
