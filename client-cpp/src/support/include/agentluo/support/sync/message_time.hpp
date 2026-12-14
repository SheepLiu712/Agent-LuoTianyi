#pragma once
#include <agentluo/contracts/json.hpp>
#include <chrono>
#include <cmath>
#include <stdexcept>
#include <string_view>

namespace agentluo::sync_contract {
// Python sends naive UTC dates. Never depend on the device timezone or normalize invalid dates.
inline double message_time(const Json& value) {
    const auto invalid = [] {
        throw std::invalid_argument("invalid message timestamp");
    };
    if (value.is_number()) {
        const double seconds = value.get<double>();
        if (!std::isfinite(seconds) || seconds < 0 || seconds >= 0x1p63)
            invalid();
        return seconds;
    }
    if (!value.is_string())
        invalid();
    const std::string_view text = value.get_ref<const std::string&>();
    if (text.size() < 19 || text[4] != '-' || text[7] != '-' || (text[10] != ' ' && text[10] != 'T') ||
        text[13] != ':' || text[16] != ':')
        invalid();
    auto digits = [&](std::size_t pos, std::size_t length = 2) {
        unsigned number{};
        for (char ch : text.substr(pos, length)) {
            if (ch < '0' || ch > '9')
                invalid();
            number = number * 10 + (ch - '0');
        }
        return number;
    };
    using namespace std::chrono;
    const auto date = year(static_cast<int>(digits(0, 4))) / month(digits(5)) / day(digits(8));
    const auto hour = digits(11), minute = digits(14), second = digits(17);
    if (!date.ok() || date.year() < year(1970) || hour > 23 || minute > 59 || second > 59)
        invalid();
    std::size_t pos = 19;
    double fraction{};
    if (pos < text.size() && text[pos] == '.') {
        const auto begin = ++pos;
        unsigned scale = 1;
        while (pos < text.size() && text[pos] >= '0' && text[pos] <= '9') {
            if (++pos - begin > 6)
                invalid();
            scale *= 10;
        }
        if (begin == pos)
            invalid();
        fraction = static_cast<double>(digits(begin, pos - begin)) / scale;
    }
    int offset{};
    if (pos < text.size()) {
        const auto zone = text.substr(pos);
        if (text[10] != 'T')
            invalid();
        if (zone != "Z") {
            if (zone.size() != 6 || (zone.front() != '+' && zone.front() != '-') || zone[3] != ':')
                invalid();
            const auto h = digits(pos + 1), m = digits(pos + 4);
            if (h > 23 || m > 59)
                invalid();
            offset = static_cast<int>(h * 60 + m) * (zone.front() == '+' ? 1 : -1);
        }
    }
    const auto instant = sys_days(date) + hours(hour) + minutes(minute) + seconds(second) - minutes(offset);
    if (instant < sys_seconds{})
        invalid();
    return instant.time_since_epoch().count() + fraction;
}
} // namespace agentluo::sync_contract
