// Authentication admission and token history regressions.
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <future>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include "auth_service.hpp"
#include <gtest/gtest.h>
#include <barrier>

namespace {
using namespace agentluo;
namespace auth_capacity = agentluo::auth_detail::capacity;

TEST(AuthCapacity, IssuedTokensEvictInFifoOrderAndProtectReissuedActiveToken) {
    auth_detail::TokenRefresh refresh;
    auth_capacity::Executor executor;
    refresh.record("z-oldest");
    refresh.record("y-second");
    for (int i = 0; i < 254; ++i)
        refresh.record("m-" + std::to_string(i));
    refresh.record("a-active");
    std::optional<AuthTokens> current = AuthTokens{"login", "a-active", "user"};
    auto request = [&](const std::string& rejected) {
        return refresh.request(rejected, current, executor, [] { return AuthTokens{"next", "rotated", "user"}; });
    };
    EXPECT_THROW(request("z-oldest").get(), std::runtime_error);
    EXPECT_EQ(request("y-second").get().message_token, "a-active");
    EXPECT_EQ(request("a-active").get().message_token, "rotated");
    refresh.record("y-second");
    refresh.record("a-next");
    current->message_token = "a-next";
    EXPECT_THROW(request("m-0").get(), std::runtime_error);
    EXPECT_EQ(request("y-second").get().message_token, "a-next");
}

template <class Operation> void capacity_error(Operation operation) {
    try {
        operation();
        FAIL() << "request was accepted";
    } catch (const std::length_error& error) {
        EXPECT_EQ(std::string(error.what()).find("private-password"), std::string::npos);
    }
}

TEST(AuthCapacity, RejectsOversizedLoginBeforeIdentityChange) {
    auto session = std::make_shared<auth_session::State>();
    auth_detail::AuthService auth({{"server_url", "unsupported://local"}, {"credentials_path", "/nonexistent/auth-capacity.enc"}}, session);
    const auto generation = session->generation.load();
    capacity_error([&] { auth.login(std::string(8193, 'x'), "user", "private-password").get(); });
    capacity_error([&] { auth.login("unsupported://local", std::string(257, 'x'), "private-password").get(); });
    capacity_error([&] { auth.login(auth.server_url(), "user", std::string(1025, 'x')).get(); });
    capacity_error([&] { auth.auto_login("user", std::string(8193, 'x')).get(); });
    EXPECT_EQ(session->generation.load(), generation);
}

TEST(AuthCapacity, RejectsJsonBeforeCopyingCredentials) {
    auto session = std::make_shared<auth_session::State>();
    auth_detail::AuthService auth({{"server_url", "unsupported://local"}, {"credentials_path", "/nonexistent/auth-capacity.enc"}}, session);
    capacity_error([&] { auth.register_account({{"password", std::string(1025, 'x')}}).get(); });
    capacity_error([&] { auth.reset_account({{"new_password", std::string(1025, 'x')}}).get(); });
    capacity_error([&] {
        auth.accept_agreement({{"credential", {{"kind", "password"}, {"password", std::string(1025, 'x')}}}}).get();
    });
}

TEST(AuthCapacity, StoppedAdmissionDoesNotInvalidateIdentity) {
    auto session = std::make_shared<auth_session::State>();
    auth_detail::AuthService auth({{"server_url", "unsupported://local"}, {"credentials_path", "/nonexistent/auth-capacity.enc"}}, session);
    auth.stop();
    const auto generation = session->generation.load();
    EXPECT_THROW(auth.login(auth.server_url(), "user", "private-password").get(), std::runtime_error);
    EXPECT_THROW(auth.auto_login("user", "token").get(), std::runtime_error);
    EXPECT_THROW(auth.logout(), std::runtime_error);
    EXPECT_EQ(session->generation.load(), generation);
}

TEST(AuthCapacity, ExactStringAndDumpBoundariesAndJsonShape) {
    using namespace auth_capacity;
    for (auto limit : {kUrlBytes, kUsernameBytes, kPasswordBytes, kTokenBytes}) {
        EXPECT_NO_THROW(string_bytes(std::string(limit, 'x'), limit));
        EXPECT_THROW(string_bytes(std::string(limit + 1, 'x'), limit), std::length_error);
    }
    Json body{{"password", "p"}};
    for (int index = 0; index != 8; ++index)
        body["extra" + std::to_string(index)] = std::string(8192, 'x');
    auto& tail = body["extra7"].get_ref<std::string&>();
    tail.resize(tail.size() - (body.dump().size() - kJsonDumpBytes));
    ASSERT_EQ(body.dump().size(), kJsonDumpBytes);
    EXPECT_NO_THROW(validate_body(body, BodyKind::Register));
    tail.push_back('x');
    EXPECT_THROW(validate_body(body, BodyKind::Register), std::length_error);
    EXPECT_THROW(validate_body(Json::array(), BodyKind::Register), std::invalid_argument);
    EXPECT_THROW(validate_body({{"password", 42}}, BodyKind::Register), std::invalid_argument);
    EXPECT_THROW(validate_body({{"password", "p"}, {"accepted", "true"}}, BodyKind::Register), std::invalid_argument);
    EXPECT_THROW(validate_body({{"credential", Json::array()}}, BodyKind::Acceptance), std::invalid_argument);
    EXPECT_THROW(validate_body({{"credential", {{"kind", "unknown"}}}}, BodyKind::Acceptance), std::invalid_argument);
    EXPECT_NO_THROW(validate_body({{"password", "p"}, {"extension", {{"enabled", true}}}}, BodyKind::Register));
}

TEST(AuthCapacity, CountsRetainedStringKeyAndArrayCapacityWithoutCopies) {
    using namespace auth_capacity;
    std::string short_value = "x";
    short_value.reserve(kRequestBytes + 1);
    EXPECT_THROW(string_bytes(short_value, kPasswordBytes), std::length_error);
    Json body{{"password", "x"}};
    body["password"].get_ref<std::string&>().reserve(kRequestBytes + 1);
    EXPECT_THROW(validate_body(body, BodyKind::Register), std::length_error);
    body = {{"password", "x"}, {"extra", Json::array()}};
    body["extra"].get_ref<Json::array_t&>().reserve(kRequestBytes / sizeof(Json) + 1);
    EXPECT_THROW(validate_body(body, BodyKind::Register), std::length_error);
    body = {{"password", "x"}};
    std::string key = "extra";
    key.reserve(kRequestBytes + 1);
    body.get_ref<Json::object_t&>().emplace(std::move(key), "x");
    EXPECT_THROW(validate_body(body, BodyKind::Register), std::length_error);
    Json deep = "x";
    for (int index = 0; index != 10; ++index)
        deep = Json::array({std::move(deep)});
    EXPECT_THROW(validate_body({{"password", "x"}, {"extra", std::move(deep)}}, BodyKind::Register), std::length_error);
}

TEST(AuthCapacity, ResponseBytesDomNodesAndEscapedDumpAreBounded) {
    using namespace auth_capacity;
    const Json boundary = std::string(kResultDumpBytes - 2, 'x');
    EXPECT_NO_THROW(validate_result(boundary));
    EXPECT_EQ(parse_result(boundary.dump()), boundary);
    EXPECT_THROW(parse_result(std::string(kResultDumpBytes + 1, ' ')), std::length_error);
    EXPECT_THROW(validate_result(std::string(60000, '\0')), std::length_error);
    EXPECT_THROW(parse_result(Json(std::vector<int>(3000, 1)).dump()), std::length_error);
    Json inflated = "x";
    inflated.get_ref<std::string&>().reserve(kResultRetainedBytes + 1);
    EXPECT_THROW(validate_result(inflated), std::length_error);
    EXPECT_EQ(parse_result(R"({"note":"quoted\"\n中文"})").at("note"), "quoted\"\n中文");
}

TEST(AuthCapacity, ConcurrentAdmissionIncludesRunningTaskAndReleasesBeforeFutureDestruction) {
    auth_capacity::Executor executor;
    std::promise<void> entered, release;
    auto released = release.get_future().share();
    auto first = executor.submit([&] {
        entered.set_value();
        released.wait();
    }, 120 * 1024);
    const auto started = entered.get_future().wait_for(std::chrono::seconds(5));
    if (started != std::future_status::ready) {
        release.set_value();
        FAIL() << "worker did not start";
    }
    std::barrier start(13);
    std::vector<std::future<void>> accepted(12);
    std::atomic<int> rejected{};
    std::vector<std::thread> callers;
    for (std::size_t index = 0; index != accepted.size(); ++index)
        callers.emplace_back([&, index] {
            start.arrive_and_wait();
            try { accepted[index] = executor.submit([] {}, 120 * 1024); }
            catch (const std::length_error&) { ++rejected; }
        });
    start.arrive_and_wait();
    for (auto& thread : callers)
        thread.join();
    EXPECT_EQ(rejected.load(), 8); // Five admitted tasks, including the blocked running task.
    release.set_value();
    first.wait();
    for (auto& future : accepted)
        if (future.valid())
            future.wait();
    EXPECT_EQ(executor.retained_bytes(), 0u);
    // All completed futures remain alive here; input reservations must be gone.
    EXPECT_NO_THROW(executor.submit([] {}, 120 * 1024).get());
    auto failed = executor.submit([] { throw std::runtime_error("operation failed"); }, 120 * 1024);
    EXPECT_THROW(failed.get(), std::runtime_error);
    EXPECT_EQ(executor.retained_bytes(), 0u);
    EXPECT_NO_THROW(executor.submit([] {}, 120 * 1024).get());
    executor.stop();
    EXPECT_THROW(executor.submit([] {}, 120 * 1024), std::runtime_error);
    EXPECT_EQ(executor.retained_bytes(), 0u);
}

TEST(AuthCapacity, AdmissionRejectionAndStoppedSubmissionDoNotLeakLease) {
    auth_capacity::Executor executor;
    EXPECT_THROW(executor.submit([] {}, auth_capacity::kRequestBytes + 1), std::length_error);
    EXPECT_EQ(executor.retained_bytes(), 0u);
    executor.stop();
    EXPECT_THROW(executor.submit([] {}), std::runtime_error);
    EXPECT_EQ(executor.retained_bytes(), 0u);
}

TEST(AuthCapacity, CompletedFutureDoesNotRetainCapturedInput) {
    auth_capacity::Executor executor;
    auto input = std::make_shared<std::string>(60000, 'x');
    const auto bytes = auth_capacity::string_bytes(*input, 60000);
    std::weak_ptr<std::string> retained = input;
    auto completed = executor.submit([input = std::move(input)] { return input->size(); }, bytes);
    ASSERT_EQ(completed.wait_for(std::chrono::seconds(5)), std::future_status::ready);
    EXPECT_TRUE(retained.expired());
    EXPECT_EQ(executor.retained_bytes(), 0u);
    EXPECT_EQ(completed.get(), 60000u);
}
} // namespace
