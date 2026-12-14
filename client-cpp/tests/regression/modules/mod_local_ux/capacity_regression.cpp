/**
 * 依赖真实本地 UX 实现，回归总账号/字节上限、写盘回滚、重开与 future 保留额度。
 */
#include <agentluo/contracts/local_ux.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <future>
#include <optional>
#include <stdexcept>
#include <string>
#include <vector>
#include "module.cpp"
#include <fstream>
#include <gtest/gtest.h>
#include <sys/stat.h>

namespace {
using namespace agentluo;
using namespace agentluo::local_ux_detail;
class LocalUxCapacity : public ::testing::Test {
  protected:
    std::filesystem::path directory_;
    ServiceRegistry services_;
    void SetUp() override {
        auto pattern = (std::filesystem::temp_directory_path() / "agentluo-ux-capacity-XXXXXX").string();
        ASSERT_NE(::mkdtemp(pattern.data()), nullptr);
        directory_ = pattern;
    }
    void TearDown() override {
        if (directory_.parent_path() == std::filesystem::temp_directory_path() &&
            directory_.filename().string().starts_with("agentluo-ux-capacity-"))
            std::filesystem::remove_all(directory_);
    }
    Json config() const {
        return {{"data_dir", directory_.string()}};
    }
};

TEST_F(LocalUxCapacity, AccountLimitCombinesDraftAndAnchorKeysWithoutEviction) {
    LocalUx service(services_, config());
    for (std::size_t index = 0; index < kMaximumAccounts; ++index)
        service.set_reading_anchor("account-" + std::to_string(index), "message").get();
    EXPECT_THROW(service.save_draft("overflow", "must not persist", "").get(), std::length_error);
    service.save_draft("account-0", "kept", "").get();
    LocalUx reopened(services_, config());
    EXPECT_FALSE(reopened.load_draft("overflow").get());
    ASSERT_TRUE(reopened.load_draft("account-0").get());
    EXPECT_EQ(reopened.load_draft("account-0").get()->text, "kept");
}

TEST_F(LocalUxCapacity, TotalDraftBytesAndFailedAtomicWritePreservePreviousState) {
    LocalUx service(services_, config());
    for (int index = 0; index < 3; ++index)
        service.save_draft("account-" + std::to_string(index), std::string(kMaximumDraftBytes, 'x'), "").get();
    EXPECT_THROW(service.save_draft("overflow", std::string(kMaximumDraftBytes, 'y'), "").get(), std::length_error);
    const auto file = directory_ / "local_ux.json";
    std::filesystem::rename(file, directory_ / "saved.json");
    std::filesystem::create_directory(file);
    EXPECT_THROW(service.save_draft("account-0", "replace", "").get(), std::exception);
    EXPECT_EQ(service.load_draft("account-0").get()->text, std::string(kMaximumDraftBytes, 'x'));
    std::filesystem::remove(file);
    std::filesystem::rename(directory_ / "saved.json", file);
    LocalUx reopened(services_, config());
    EXPECT_FALSE(reopened.load_draft("overflow").get());
    struct stat status{};
    ASSERT_EQ(::stat(file.c_str(), &status), 0);
    EXPECT_EQ(status.st_mode & 0777, 0600);
}

TEST_F(LocalUxCapacity, LimitsApplyBeforeCopyAndSavedFileParse) {
    LocalUx service(services_, config());
    EXPECT_THROW(service.save_draft(std::string(kMaximumAccountBytes + 1, 'a'), "", "").get(), std::invalid_argument);
    EXPECT_THROW(service.save_draft("a", std::string(kMaximumDraftBytes + 1, 'x'), "").get(), std::length_error);
    EXPECT_THROW(service.set_reading_anchor("a", std::string(kMaximumAnchorBytes + 1, 'x')).get(), std::length_error);
    std::ofstream file(directory_ / "local_ux.json", std::ios::binary);
    file << std::string(kMaximumFileBytes + 1, ' ');
    file.close();
    EXPECT_THROW(LocalUx(services_, config()), std::length_error);
}

TEST_F(LocalUxCapacity, CompletedDraftFuturesStillConsumeAdmissionUntilReleased) {
    LocalUx service(services_, config());
    service.save_draft("a", "draft", "").get();
    auto first = service.load_draft("a");
    first.wait();
    auto second = service.load_draft("a");
    second.wait();
    auto third = service.load_draft("a");
    third.wait();
    EXPECT_THROW(service.load_draft("a").get(), std::length_error);
    first = {};
    EXPECT_NO_THROW(service.load_draft("a").get());
}

TEST_F(LocalUxCapacity, StoppedServiceRejectsEveryEntryPointSynchronouslyBeforeValidation) {
    LocalUx service(services_, config());
    service.shutdown();
    EXPECT_THROW(service.save_draft("a", "text", ""), std::runtime_error);
    EXPECT_THROW(service.load_draft("a"), std::runtime_error);
    EXPECT_THROW(service.clear_draft("a"), std::runtime_error);
    EXPECT_THROW(service.set_reading_anchor("a", "message"), std::runtime_error);
    EXPECT_THROW(service.get_reading_anchor("a"), std::runtime_error);
    EXPECT_THROW(service.list_quick_prompts(), std::runtime_error);
    EXPECT_THROW(service.set_quick_prompts({"prompt"}), std::runtime_error);
    EXPECT_THROW(service.cache_stats(), std::runtime_error);
    EXPECT_THROW(service.set_cache_quota_mib(1), std::runtime_error);
    EXPECT_THROW(service.prune_cache("all"), std::runtime_error);
    EXPECT_THROW(service.save_draft("", "", ""), std::runtime_error);
    EXPECT_THROW(service.load_draft(""), std::runtime_error);
    EXPECT_THROW(service.clear_draft(""), std::runtime_error);
    EXPECT_THROW(service.set_reading_anchor("", ""), std::runtime_error);
    EXPECT_THROW(service.get_reading_anchor(""), std::runtime_error);
    EXPECT_THROW(service.set_quick_prompts(std::vector<std::string>(kMaximumPrompts + 1, "x")), std::runtime_error);
    EXPECT_THROW(service.set_cache_quota_mib(kMaximumQuotaMib + 1), std::runtime_error);
    EXPECT_THROW(service.prune_cache(std::string(65, 'x')), std::runtime_error);
}

TEST_F(LocalUxCapacity, StoppedServiceRejectsBeforeExhaustedAdmission) {
    LocalUx service(services_, config());
    auto first = service.load_draft("a");
    first.wait();
    auto second = service.load_draft("a");
    second.wait();
    auto third = service.load_draft("a");
    third.wait();
    std::future<std::optional<LocalDraft>> rejected;
    ASSERT_NO_THROW(rejected = service.load_draft("a"));
    EXPECT_THROW(rejected.get(), std::length_error);
    service.shutdown();
    EXPECT_THROW(service.load_draft("a"), std::runtime_error);
    EXPECT_NO_THROW(first.get());
    EXPECT_NO_THROW(second.get());
    EXPECT_NO_THROW(third.get());
}

TEST_F(LocalUxCapacity, RunningValidationRejectionsRemainInFutures) {
    LocalUx service(services_, config());
    std::future<void> rejected;
    ASSERT_NO_THROW(rejected = service.save_draft("", "text", ""));
    EXPECT_THROW(rejected.get(), std::invalid_argument);
    ASSERT_NO_THROW(rejected = service.set_quick_prompts(std::vector<std::string>(kMaximumPrompts + 1, "x")));
    EXPECT_THROW(rejected.get(), std::length_error);
}

TEST_F(LocalUxCapacity, RejectedFutureRetainsModuleIdentityUntilReleased) {
    auto library = std::make_shared<int>(1);
    std::weak_ptr<int> lifetime = library;
    std::unique_ptr<LocalUx> service;
    {
        ResourceScope scope({"local_ux", library});
        service = std::make_unique<LocalUx>(services_, config());
    }
    auto rejected = service->save_draft("", "text", "");
    service->shutdown();
    service.reset();
    library.reset();
    EXPECT_FALSE(lifetime.expired());
    EXPECT_THROW(rejected.get(), std::invalid_argument);
    rejected = {};
    EXPECT_TRUE(lifetime.expired());
}
} // 匿名命名空间
