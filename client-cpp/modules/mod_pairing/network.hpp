/**
 * 依赖 POSIX IPv4 与网卡枚举接口，校验局域网、回环地址、对端网段与可公布地址。
 */
#pragma once

#include <algorithm>
#include <arpa/inet.h>
#include <cstdint>
#include <ifaddrs.h>
#include <memory>
#include <net/if.h>
#include <stdexcept>
#include <string>
#include <vector>

namespace agentluo::pairing_detail {
inline bool is_loopback_address(std::uint32_t address) {
    return (ntohl(address) >> 24) == 127;
}
inline bool is_private_address(std::uint32_t address) {
    const auto host_address = ntohl(address);
    return (host_address >> 24) == 10 || (host_address >> 20) == 0xac1 || (host_address >> 16) == 0xc0a8 ||
           (host_address >> 16) == 0xa9fe;
}

class PairingNetwork {
    struct Interface {
        std::uint32_t address_, mask_;
    };
    std::vector<Interface> interfaces_;

  public:
    PairingNetwork() {
        ifaddrs* head = nullptr;
        if (::getifaddrs(&head) != 0)
            throw std::runtime_error("pairing LAN enumeration failed");
        std::unique_ptr<ifaddrs, decltype(&::freeifaddrs)> held(head, ::freeifaddrs);
        for (auto* interface = head; interface; interface = interface->ifa_next)
            if (interface->ifa_addr && interface->ifa_netmask && interface->ifa_addr->sa_family == AF_INET &&
                (interface->ifa_flags & IFF_UP))
                interfaces_.push_back({reinterpret_cast<sockaddr_in*>(interface->ifa_addr)->sin_addr.s_addr,
                                       reinterpret_cast<sockaddr_in*>(interface->ifa_netmask)->sin_addr.s_addr});
    }

    bool has_assigned_address(std::uint32_t address) const {
        return std::any_of(interfaces_.begin(), interfaces_.end(), [&](auto interface) {
            return interface.address_ == address;
        });
    }

    bool accepts_peer(std::uint32_t address) const {
        if (is_loopback_address(address))
            return true;
        if (!is_private_address(address))
            return false;
        return std::any_of(interfaces_.begin(), interfaces_.end(), [&](auto interface) {
            return is_private_address(interface.address_) && interface.mask_ &&
                   (interface.address_ & interface.mask_) == (address & interface.mask_);
        });
    }

    std::string advertised_address(std::uint32_t bound, const std::string& requested) const {
        in_addr address{};
        if (!requested.empty()) {
            if (::inet_pton(AF_INET, requested.c_str(), &address) != 1 || !has_assigned_address(address.s_addr))
                return {};
            if (bound && address.s_addr != bound)
                return {};
            if (!is_private_address(address.s_addr) &&
                !(is_loopback_address(bound) && is_loopback_address(address.s_addr)))
                return {};
        } else if (bound) {
            address.s_addr = bound;
            if (!has_assigned_address(bound))
                return {};
        } else {
            const auto found = std::find_if(interfaces_.begin(), interfaces_.end(), [](auto interface) {
                return is_private_address(interface.address_);
            });
            if (found == interfaces_.end())
                return {};
            address.s_addr = found->address_;
        }
        char text[INET_ADDRSTRLEN]{};
        return ::inet_ntop(AF_INET, &address, text, sizeof(text)) ? text : "";
    }
};

} // namespace agentluo::pairing_detail
