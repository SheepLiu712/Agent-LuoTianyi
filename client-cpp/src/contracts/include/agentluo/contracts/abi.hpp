#pragma once
#include <agentluo/contracts/json.hpp>
#include <agentluo/kernel/module.hpp>
#include <cstring>
#include <stdexcept>

namespace agentluo {
inline constexpr std::size_t kPublicContractMajor = 5;
inline constexpr std::size_t kPublicContractMinor = 0;

consteval auto contracts_abi_fingerprint() {
    return detail::abi_fingerprint([](auto text, auto number) {
        text("contract=");
        number(kPublicContractMajor);
        text(".");
        number(kPublicContractMinor);
        text(";json=");
        number(sizeof(Json));
        text(";jsonver=");
        number(NLOHMANN_JSON_VERSION_MAJOR);
        text(".");
        number(NLOHMANN_JSON_VERSION_MINOR);
        text(".");
        number(NLOHMANN_JSON_VERSION_PATCH);
    });
}
inline void validate_contracts_abi(const std::function<void*(const char*)>& lookup) {
    const auto fingerprint = reinterpret_cast<const char* (*)()>(lookup("agentluo_contracts_abi_fingerprint"));
    const char* actual = fingerprint ? fingerprint() : nullptr;
    constexpr auto expected = contracts_abi_fingerprint();
    if (!actual || std::strcmp(actual, expected.data()) != 0)
        throw std::runtime_error("contracts ABI fingerprint mismatch");
}
}

#define AGENTLUO_EXPORT_CONTRACTS_ABI()                                                           \
    extern "C" AGENTLUO_MODULE_EXPORT const char* agentluo_contracts_abi_fingerprint() {            \
        static constexpr auto fingerprint = agentluo::contracts_abi_fingerprint();                 \
        return fingerprint.data();                                                                \
    }
#define AGENTLUO_EXPORT_CONTRACT_MODULE(ClassName) \
    AGENTLUO_EXPORT_CONTRACTS_ABI()               \
    AGENTLUO_EXPORT_MODULE(ClassName)
