#include <agentluo/contracts/message.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/sync.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <future>
#include <optional>
#include <stdexcept>
#include <string>
#include <utility>
#include "store.hpp"
using namespace agentluo;
using sync_core::memory::MemorySync;
#include "regression_check.hpp"
#include <iostream>

namespace {
class TestAuth final : public IAuthService {
  public:
    std::optional<AuthTokens> tokens() const override {
        return AuthTokens{"login", "message", "account-a"};
    }
    std::string server_url() const override {
        return "http://127.0.0.1:1";
    }
    std::future<AuthTokens> login(std::string, std::string, std::string) override {
        throw std::logic_error("unused");
    }
    std::future<AuthTokens> auto_login(std::string, std::string) override {
        throw std::logic_error("unused");
    }
    std::shared_future<AuthTokens> refresh_message_token(std::string) override {
        throw std::logic_error("unused");
    }
    std::future<Json> register_account(Json) override {
        throw std::logic_error("unused");
    }
    std::future<Json> reset_account(Json) override {
        throw std::logic_error("unused");
    }
    std::future<Json> get_agreement_policy() override {
        throw std::logic_error("unused");
    }
    std::future<AgreementDocument> agreement() override {
        throw std::logic_error("unused");
    }
    std::future<void> accept_agreement(Json) override {
        throw std::logic_error("unused");
    }
    void logout() override {
        throw std::logic_error("unused");
    }
};

void seed(MemorySync& sync) {
    ChatMessageItem item;
    item.uuid = "seed";
    item.chat_index = 1;
    item.role = "assistant";
    sync.apply_committed_message("epoch", 1, item).get();
}

void expect_conflict(MemorySync& sync, PendingRequest request) {
    bool rejected = false;
    try {
        sync.put_pending(std::move(request)).get();
    } catch (const std::invalid_argument&) {
        rejected = true;
    }
    REGRESSION_CHECK(rejected);
}
} // 匿名命名空间

int main() {
    EventBus events;
    auto auth = std::make_shared<TestAuth>();
    auto session = std::make_shared<auth_session::State>();
    MemorySync sync(auth, events, {{"max_confirmed_requests", 3}, {"max_confirmed_bytes", 2048}}, session);
    seed(sync);
    PendingRequest image{
        "image",
        "epoch",
        {{"type", "user_image"},
         {"payload", {{"image_base64", std::string(4 * 1024 * 1024, 'A')}, {"image_client_path", "/first"}}}},
        nullptr};
    sync.put_pending(image).get();
    sync.confirm_pending("image", {{"ok", true}, {"index", 1}}).get();
    auto records = sync.list_pending().get();
    REGRESSION_CHECK(records.size() == 1 && records.front().body.is_null());
    image.body["payload"]["image_client_path"] = "/second";
    sync.put_pending(image).get();
    sync.confirm_pending("image", {{"ok", false}, {"index", 99}}).get();
    records = sync.list_pending().get();
    REGRESSION_CHECK(records.front().receipt.at("ok") == true && records.front().receipt.at("index") == 1);
    image.body["payload"]["image_base64"] = "different";
    expect_conflict(sync, image);
    image.epoch = "other";
    expect_conflict(sync, image);

    sync.put_pending({"unconfirmed", "epoch", {{"type", "user_text"}}, nullptr}).get();
    for (int i = 0; i < 100; ++i) {
        const auto id = "voice-" + std::to_string(i);
        PendingRequest voice{id,
                             "epoch",
                             {{"type", "user_voice"}, {"payload", {{"audio_base64", std::string(128 * 1024, 'B')}}}},
                             nullptr};
        sync.put_pending(voice).get();
        sync.confirm_pending(id, {{"ok", true}}).get();
        sync.put_pending(voice).get();
        records = sync.list_pending().get();
        REGRESSION_CHECK(records.size() <= 4);
        std::size_t retained{};
        for (const auto& record : records)
            retained += record.body.dump().size() + record.receipt.dump().size();
        REGRESSION_CHECK(retained < 2048);
    }
    records = sync.list_pending().get();
    REGRESSION_CHECK(records.front().request_id == "unconfirmed" && records.front().receipt.is_null());
    sync.put_pending({"large-receipt", "epoch", {{"type", "user_text"}}, nullptr}).get();
    sync.confirm_pending("large-receipt", {{"data", std::string(4096, 'x')}}).get();
    records = sync.list_pending().get();
    REGRESSION_CHECK(records.size() == 1 && records.front().request_id == "unconfirmed");
    expect_conflict(sync, {"image", "epoch", {{"type", "different"}}, nullptr});
    sync.put_pending({"imported",
                      "epoch",
                      {{"type", "user_image"}, {"payload", {{"image_base64", std::string(1024 * 1024, 'C')}}}},
                      {{"ok", true}}})
        .get();
    records = sync.list_pending().get();
    REGRESSION_CHECK(records.back().request_id == "imported" && records.back().body.is_null());
    expect_conflict(sync, {"imported", "epoch", {{"type", "different"}}, nullptr});
    std::cout << "memory confirmation regression: PASS\n";
}
