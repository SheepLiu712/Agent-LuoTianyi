#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/kernel_control.hpp>
#include <gtest/gtest.h>
#include <string>
#include <string_view>
#include <type_traits>

namespace {
constexpr auto kFingerprint = agentluo::detail::module_abi_fingerprint();
constexpr std::string_view kFingerprintView{kFingerprint.data()};
static_assert(agentluo::kModuleAbiVersion == 5);
static_assert(agentluo::kPublicContractMajor == 5);
static_assert(agentluo::kPublicContractMinor == 0);
static_assert(kFingerprintView.starts_with("abi=5;cpp="));
static_assert(kFingerprintView.size() < kFingerprint.size());
static_assert(kFingerprint.back() == '\0');
static_assert(std::is_trivially_destructible_v<decltype(kFingerprint)>);

TEST(KernelAbi, ManifestDefaultsToCurrentModuleAbi) {
    const agentluo::ModuleManifest manifest{"abi_probe"};
    EXPECT_EQ(manifest.api_version, agentluo::kModuleAbiVersion);
    EXPECT_EQ(manifest.api_version, AGENTLUO_MODULE_ABI_VERSION);
    // 服务版本独立于模块 ABI，继续默认 v1。
    EXPECT_EQ(agentluo::ServiceDescriptor{}.interface_version, 1);
    EXPECT_EQ(agentluo::ServiceDependency{}.min_version, 1);
}

TEST(KernelAbi, ControlValuesPreserveVersionsAndDefaultToNoCancellation) {
    const agentluo::KernelProvidedService provided{"test.versioned.v1", 3};
    EXPECT_EQ(provided.service_id, "test.versioned.v1");
    EXPECT_EQ(provided.interface_version, 3);
    const agentluo::KernelControlOptions options;
    EXPECT_FALSE(options.request_alive);
    static_assert(std::is_same_v<decltype(options.request_alive),
                                std::shared_ptr<const std::atomic<bool>>>);
}

TEST(KernelAbi, FingerprintUsesSemanticContractAndLayoutFields) {
    const std::string fingerprint = agentluo::agentluo_expected_abi_fingerprint();
    EXPECT_EQ(fingerprint, kFingerprintView);
    EXPECT_TRUE(fingerprint.starts_with("abi=5;"));
    EXPECT_EQ(fingerprint.find("json"), std::string::npos);
    EXPECT_EQ(fingerprint.find("contract"), std::string::npos);
    constexpr auto contracts = agentluo::contracts_abi_fingerprint();
    EXPECT_EQ(std::string(contracts.data()), "contract=5.0;json=" + std::to_string(sizeof(agentluo::Json)) +
              ";jsonver=" + std::to_string(NLOHMANN_JSON_VERSION_MAJOR) + "." +
              std::to_string(NLOHMANN_JSON_VERSION_MINOR) + "." + std::to_string(NLOHMANN_JSON_VERSION_PATCH));
    for (const auto* field : {";cpp=", ";ptr=", ";manifest=", ";context=", ";string=", ";identity=", ";spec="})
        EXPECT_NE(fingerprint.find(field), std::string::npos) << field;
#ifdef _GLIBCXX_USE_CXX11_ABI
    EXPECT_NE(fingerprint.find(";cxx11abi=" + std::to_string(_GLIBCXX_USE_CXX11_ABI)), std::string::npos);
#endif
#ifdef _GLIBCXX_DEBUG
    EXPECT_NE(fingerprint.find(";glibcxx_debug=1"), std::string::npos);
#endif
#ifdef _LIBCPP_ABI_VERSION
    EXPECT_NE(fingerprint.find(";libcppabi=" + std::to_string(_LIBCPP_ABI_VERSION)), std::string::npos);
#endif
}
}
