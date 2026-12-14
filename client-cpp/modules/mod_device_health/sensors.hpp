#pragma once

#include <agentluo/contracts/device_health.hpp>
#include <algorithm>
#include <cctype>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <optional>
#include <string>
#include <system_error>
#include <vector>

namespace agentluo::device_health_detail {
namespace fs = std::filesystem;

inline std::vector<fs::path> entries(const fs::path& root) {
    std::vector<fs::path> paths;
    std::error_code error;
    fs::directory_iterator current(root, fs::directory_options::skip_permission_denied, error), end;
    while (!error && current != end) {
        paths.push_back(current->path());
        current.increment(error);
    }
    std::sort(paths.begin(), paths.end());
    return paths;
}

inline std::string read_text(const fs::path& file) {
    std::ifstream input(file);
    std::string text;
    std::getline(input, text);
    return text;
}

inline std::optional<double> read_number(const fs::path& file) {
    std::ifstream input(file);
    double value{};
    if (!(input >> value) || !std::isfinite(value) || !(input >> std::ws).eof())
        return {};
    return value;
}

inline void collect_temperature(const fs::path& root, DeviceHealthSnapshot& snapshot) {
    bool preferred = false;
    const auto consider = [&](const fs::path& file, std::string label) {
        const auto reading = read_number(file);
        if (!reading)
            return;
        auto type = label;
        std::transform(type.begin(), type.end(), type.begin(), [](unsigned char ch) { return std::tolower(ch); });
        const bool processor = type.find("cpu") != type.npos || type.find("soc") != type.npos ||
                               type.find("coretemp") != type.npos || type.find("x86_pkg_temp") != type.npos;
        const auto celsius = *reading / 1000.0;
        if (preferred && !processor)
            return;
        if (snapshot.has_temp && processor == preferred && celsius <= snapshot.soc_temp_celsius)
            return;
        preferred = processor;
        snapshot.has_temp = true;
        snapshot.soc_temp_celsius = celsius;
        snapshot.temp_source = file.lexically_relative(root).string();
        if (!label.empty())
            snapshot.temp_source += " (" + label + ")";
    };
    for (const auto& zone : entries(root / "class/thermal")) {
        if (zone.filename().string().starts_with("thermal_zone"))
            consider(zone / "temp", read_text(zone / "type"));
    }
    if (snapshot.has_temp)
        return;
    for (const auto& monitor : entries(root / "class/hwmon")) {
        const auto name = read_text(monitor / "name");
        for (const auto& file : entries(monitor)) {
            const auto key = file.filename().string();
            if (!key.starts_with("temp") || !key.ends_with("_input") || key.size() <= 10 ||
                key.find_first_not_of("0123456789", 4) != key.size() - 6)
                continue;
            const auto label = read_text(monitor / (key.substr(0, key.size() - 6) + "_label"));
            consider(file, label.empty() ? name : name + " " + label);
        }
    }
}

inline void collect_light(const fs::path& root, DeviceHealthSnapshot& snapshot) {
    for (const auto& device : entries(root / "bus/iio/devices")) {
        if (!device.filename().string().starts_with("iio:device"))
            continue;
        auto lux = read_number(device / "in_illuminance_input");
        if (!lux || *lux < 0) {
            const auto raw = read_number(device / "in_illuminance_raw");
            const auto scale = read_number(device / "in_illuminance_scale");
            if (!raw || !scale || *raw < 0 || *scale <= 0)
                continue;
            lux = *raw * *scale;
        }
        if (std::isfinite(*lux)) {
            snapshot.ambient_lux = *lux;
            snapshot.has_ambient_light = true;
            return;
        }
    }
}

inline void collect_power(const fs::path& root, DeviceHealthSnapshot& snapshot) {
    for (const auto& supply : entries(root / "class/power_supply")) {
        const auto type = read_text(supply / "type");
        if (type == "Battery") {
            if (read_number(supply / "present") == 0 || snapshot.battery_percent >= 0)
                continue;
            const auto capacity = read_number(supply / "capacity");
            const auto status = read_text(supply / "status");
            if (capacity && *capacity >= 0 && *capacity <= 100) {
                snapshot.battery_percent = *capacity;
                snapshot.battery_status = "Unknown";
                snapshot.has_power_supply = true;
            }
            if (status == "Charging" || status == "Discharging" || status == "Full" ||
                status == "Not charging" || status == "Unknown") {
                snapshot.battery_status = status;
                snapshot.has_power_supply = true;
            }
        } else if (type == "Mains" || type.starts_with("USB") || type == "Wireless") {
            const auto online = read_number(supply / "online");
            if (online == 0 || online == 1) {
                snapshot.on_ac_power |= online == 1;
                snapshot.has_power_supply = true;
            }
        }
    }
}
} // namespace agentluo::device_health_detail
