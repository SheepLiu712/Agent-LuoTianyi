#pragma once

#include "sensors.hpp"
#include <agentluo/contracts/device_health.hpp>
#include <agentluo/kernel/module.hpp>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <limits>
#include <sstream>
#include <stdexcept>
#include <string>
#include <sys/statvfs.h>

namespace agentluo::device_health_detail {
constexpr std::uint64_t kKibPerMib = 1024;
constexpr std::uint64_t kBytesPerMib = 1024 * 1024;

struct BudgetState {
    bool ram{}, disk{}, temperature{};
    bool operator==(const BudgetState&) const = default;
};

class HealthCollector {
    fs::path proc_root_, sys_root_;
    std::string disk_path_;
    Json budget_;
    bool have_cpu_{};
    std::uint64_t last_cpu_total_ticks_{}, last_cpu_idle_ticks_{};

    static std::uint64_t block_bytes(std::uint64_t blocks, std::uint64_t size_bytes) {
        return size_bytes && blocks > std::numeric_limits<std::uint64_t>::max() / size_bytes
                   ? std::numeric_limits<std::uint64_t>::max()
                   : blocks * size_bytes;
    }

    void collect_memory(DeviceHealthSnapshot& snapshot) const {
        std::string line;
        std::ifstream memory(proc_root_ / "meminfo");
        while (std::getline(memory, line)) {
            std::istringstream row(line);
            std::string key, unit;
            std::uint64_t value_kib{};
            if (!(row >> key >> std::ws) || row.peek() == '-' || !(row >> value_kib >> unit) || unit != "kB")
                continue;
            if (key == "MemTotal:")
                snapshot.mem_total_kib = value_kib;
            else if (key == "MemAvailable:") {
                snapshot.mem_available_kib = value_kib;
                snapshot.has_ram = true;
            } else if (key == "SwapTotal:")
                snapshot.swap_total_kib = value_kib;
            else if (key == "SwapFree:")
                snapshot.swap_free_kib = value_kib;
        }
    }

    void collect_cpu(DeviceHealthSnapshot& snapshot) {
        std::ifstream cpu(proc_root_ / "stat");
        std::string line;
        if (!std::getline(cpu, line))
            return;
        std::istringstream row(line);
        std::string key;
        row >> key;
        std::uint64_t total{}, idle{}, value{};
        int count{};
        // guest 与 guest_nice 已包含在 user/nice 中，只累计前八项。
        while (count < 8 && row >> value) {
            if (value > std::numeric_limits<std::uint64_t>::max() - total)
                return;
            total += value;
            if (count == 3 || count == 4)
                idle += value;
            ++count;
        }
        if (key != "cpu" || count < 4)
            return;
        if (have_cpu_ && total > last_cpu_total_ticks_ && idle >= last_cpu_idle_ticks_) {
            const auto delta = total - last_cpu_total_ticks_;
            const auto idle_delta = idle - last_cpu_idle_ticks_;
            if (idle_delta <= delta)
                snapshot.cpu_usage_percent =
                    100.0 * static_cast<double>(delta - idle_delta) / static_cast<double>(delta);
        }
        last_cpu_total_ticks_ = total;
        last_cpu_idle_ticks_ = idle;
        have_cpu_ = true;
    }

    void collect_disk(DeviceHealthSnapshot& snapshot) const {
        snapshot.disk_path = disk_path_;
        struct statvfs disk{};
        if (::statvfs(disk_path_.c_str(), &disk) != 0)
            return;
        const auto block_size_bytes = disk.f_frsize ? disk.f_frsize : disk.f_bsize;
        snapshot.disk_total_bytes = block_bytes(disk.f_blocks, block_size_bytes);
        snapshot.disk_available_bytes = block_bytes(disk.f_bavail, block_size_bytes);
        snapshot.has_disk = true;
    }

    void collect_devices(DeviceHealthSnapshot& snapshot) const {
        for (const auto& interface : entries(sys_root_ / "class/net")) {
            if (interface.filename() != "lo" && read_text(interface / "operstate") == "up")
                snapshot.network_interfaces_up.push_back(interface.filename().string());
        }
        std::ifstream cards(proc_root_ / "asound/cards");
        std::string line;
        while (std::getline(cards, line)) {
            std::istringstream row(line);
            int id{};
            char bracket{};
            if (row >> id >> bracket && id >= 0 && bracket == '[')
                ++snapshot.alsa_card_count;
        }
        snapshot.alsa_devices_present = snapshot.alsa_card_count > 0;
    }

    BudgetState check_budget(DeviceHealthSnapshot& snapshot) const {
        BudgetState state;
        state.ram = snapshot.has_ram && budget_.contains("min_free_ram_mib") &&
                    static_cast<long double>(snapshot.mem_available_kib) / kKibPerMib <
                        budget_.at("min_free_ram_mib").get<double>();
        state.disk = snapshot.has_disk && budget_.contains("min_free_disk_mib") &&
                     static_cast<long double>(snapshot.disk_available_bytes) / kBytesPerMib <
                         budget_.at("min_free_disk_mib").get<double>();
        state.temperature = snapshot.has_temp && budget_.contains("max_temp_c") &&
                            snapshot.soc_temp_celsius > budget_.at("max_temp_c").get<double>();
        if (state.ram)
            snapshot.alerts.push_back(
                "min_free_ram_mib exceeded: available=" + std::to_string(snapshot.mem_available_kib) + " KiB");
        if (state.disk)
            snapshot.alerts.push_back(
                "min_free_disk_mib exceeded: available=" + std::to_string(snapshot.disk_available_bytes) +
                " bytes at " + snapshot.disk_path);
        if (state.temperature)
            snapshot.alerts.push_back("max_temp_c exceeded: temperature=" + std::to_string(snapshot.soc_temp_celsius) +
                                      " C");
        snapshot.budget_exceeded = !snapshot.alerts.empty();
        return state;
    }

  public:
    HealthCollector(ModuleContext& context, const Json& config)
        : proc_root_(config.value("proc_root", std::string("/proc"))),
          sys_root_(config.value("sys_root", std::string("/sys"))),
          disk_path_(config.value(
              "disk_path", context.paths().data_dir.empty() ? std::string(".") : context.paths().data_dir)),
          budget_(config.value("resource_budget", Json::object())) {
        if (proc_root_.empty() || sys_root_.empty() || disk_path_.empty())
            throw std::invalid_argument("health paths must not be empty");
        if (!budget_.is_object())
            throw std::invalid_argument("resource_budget must be an object");
        for (const auto* key : {"min_free_ram_mib", "min_free_disk_mib", "max_temp_c"}) {
            if (!budget_.contains(key))
                continue;
            if (!budget_.at(key).is_number())
                throw std::invalid_argument(std::string(key) + " must be numeric");
            const auto value = budget_.at(key).get<double>();
            if (!std::isfinite(value) || (std::string(key) != "max_temp_c" && value < 0))
                throw std::invalid_argument(std::string("invalid ") + key);
        }
    }

    DeviceHealthSnapshot collect(BudgetState& state) {
        DeviceHealthSnapshot snapshot;
        collect_memory(snapshot);
        collect_cpu(snapshot);
        collect_disk(snapshot);
        collect_temperature(sys_root_, snapshot);
        collect_light(sys_root_, snapshot);
        collect_power(sys_root_, snapshot);
        collect_devices(snapshot);
        state = check_budget(snapshot);
        return snapshot;
    }

    Json budget_config() const {
        return budget_;
    }
};
} // namespace agentluo::device_health_detail
