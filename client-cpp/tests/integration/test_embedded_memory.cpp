/**
 * 独占低内存回归；主控需注册独立 Linux 测试目标，链接 kernel、GTest、ALSA、curl、SQLite、Crypto。
 */
#ifdef AGENTLUO_DYNAMIC_MODULES
#undef AGENTLUO_DYNAMIC_MODULES
#endif
#define AGENTLUO_DYNAMIC_MODULES 0
#include <agentluo/contracts/message.hpp>
#include <agentluo/contracts/audio.hpp>
#include <agentluo/contracts/audio_codec.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/sync.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <functional>
#include <future>
#include <optional>
#include <span>
#include <stdexcept>
#include <string>
#include <vector>
#include "mod_audio/audio_service.hpp"
#include "mod_sync_memory/store.hpp"
#include "mod_sync_sqlite/store.hpp"
using agentluo::sync_core::memory::MemorySync;
using agentluo::sync_core::sqlite::SqliteSync;
using agentluo::sync_core::sqlite::Statement;
#include "mod_audio_replay/module.cpp"
#include <gtest/gtest.h>

namespace {
using namespace std::chrono_literals;
class EmbeddedAuth final : public IAuthService {
  public:
    std::atomic<bool> logged_in{true};
    std::string message_token{"message"};
    std::optional<AuthTokens> tokens() const override {
        if (!logged_in)
            return std::nullopt;
        return AuthTokens{"login", message_token, "embedded"};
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
    }
};
class EmbeddedMemory : public ::testing::Test {
  protected:
    EventBus events;
    std::shared_ptr<auth_session::State> session = std::make_shared<auth_session::State>();
    std::shared_ptr<EmbeddedAuth> auth = std::make_shared<EmbeddedAuth>();
    std::filesystem::path root;
    void SetUp() override {
        auto pattern = (std::filesystem::temp_directory_path() / "agentluo-embedded-XXXXXX").string();
        const auto* made = ::mkdtemp(pattern.data());
        ASSERT_NE(made, nullptr);
        root = made;
        const sync_core::AccountScope account{auth->server_url(), "embedded", "luotianyi"};
        storage::atomic_write(root / (account.key() + ".identity"), "history-embedded");
    }
    void TearDown() override {
        if (root.parent_path() == std::filesystem::temp_directory_path() &&
            root.filename().string().starts_with("agentluo-embedded-"))
            std::filesystem::remove_all(root);
    }
    static void seed(ISyncService& sync, int index = 1, std::size_t text_bytes = 0) {
        ChatMessageItem item;
        item.uuid = "message-" + std::to_string(index);
        item.chat_index = index;
        item.role = "assistant";
        item.text.assign(text_bytes, 'x');
        sync.apply_committed_message("epoch", index, item).get();
    }
    Json configuration() const {
        return {{"data_dir", root.string()},
                {"cache_dir", root.string()},
                {"max_pending_bytes", 8192},
                {"max_pending_requests", 2},
                {"max_confirmed_bytes", 2048},
                {"max_confirmed_requests", 2},
                {"max_history_bytes", 4096}};
    }
    static void check_pending(ISyncService& sync) {
        PendingRequest request{
            "image",
            "epoch",
            {{"type", "user_image"},
             {"payload", {{"image_base64", std::string(1000, 'A')}, {"image_client_path", "/first"}}}},
            nullptr};
        sync.put_pending(request).get();
        sync.put_pending({"other", "epoch", {{"type", "user_text"}}, nullptr}).get();
        std::future<void> rejected;
        EXPECT_NO_THROW(rejected = sync.put_pending({"full", "epoch", {{"type", "user_text"}}, nullptr}));
        ASSERT_TRUE(rejected.valid());
        EXPECT_THROW(rejected.get(), std::length_error);
        sync.confirm_pending("image", {{"ok", true}, {"index", 1}}).get();
        sync.confirm_pending("image", {{"ok", false}, {"index", 99}}).get();
        request.body["payload"]["image_client_path"] = "/second";
        EXPECT_NO_THROW(sync.put_pending(request).get());
        request.body["payload"]["image_base64"] = "different";
        EXPECT_THROW(sync.put_pending(request).get(), std::invalid_argument);
        const auto rows = sync.list_pending().get();
        ASSERT_EQ(rows.size(), 2u);
        ASSERT_TRUE(rows.front().body.is_null());
        EXPECT_EQ(rows.front().receipt.at("index").get<int>(), 1);
        EXPECT_THROW(sync.confirm_pending("other", nullptr).get(), std::invalid_argument);
    }
};
TEST_F(EmbeddedMemory, SyncSubrequestsUseRotatedTokenOnlyForCapturedGeneration) {
    const auto snapshot = auth_session::capture(*auth, session);
    auth->message_token = "rotated";
    EXPECT_EQ(sync_session::credentials(*auth, session, snapshot).message_token, "rotated");
    ++session->generation;
    EXPECT_THROW(sync_session::credentials(*auth, session, snapshot), std::runtime_error);
}
TEST_F(EmbeddedMemory, MemoryPendingAndProtectedMediaHaveHardAdmissionBounds) {
    auto config = configuration();
    config["max_media_mib"] = 1.0 / 1024;
    config["max_media_files"] = 1;
    MemorySync sync(auth, events, config, session);
    seed(sync);
    check_pending(sync);
    const auto path = sync.store_media("first", "assistant_tts", std::vector<std::byte>(512), "wav").get();
    EXPECT_THROW(sync.store_media("second", "assistant_tts", std::vector<std::byte>(512), "wav").get(),
                 std::length_error);
    EXPECT_TRUE(std::filesystem::exists(path));
    EXPECT_LE(sync.cache_stats().get().total_bytes, 1024u);
    sync.set_cache_quota_mib(0).get();
    EXPECT_TRUE(std::filesystem::exists(path));
    EXPECT_THROW(sync.store_media("third", "assistant_tts", {std::byte{}}, "wav").get(), std::length_error);
    for (int index = 2; index < 25; ++index)
        seed(sync, index, 1000);
    const auto history = sync.cached_history(0, 200).get();
    EXPECT_LE(history.size(), 3u);
    EXPECT_THROW(seed(sync, 25, 8192), std::length_error);
}
TEST_F(EmbeddedMemory, MemoryEvictsOnlyNecessaryLruAndFailedAdmissionPreservesFiles) {
    auto config = configuration();
    config["max_media_mib"] = 1.0 / 1024;
    MemorySync sync(auth, events, config, session);
    seed(sync);
    auto add = [&](const std::string& id, std::size_t size) {
        return sync.store_media(id, "image", std::vector<std::byte>(size), "png").get();
    };
    const auto first = add("first", 300);
    const auto second = add("second", 300);
    const auto third = add("third", 300);
    EXPECT_EQ(sync.get_media_path("first", "image").get(), first);
    const auto fourth = add("fourth", 300);
    EXPECT_FALSE(std::filesystem::exists(second));
    EXPECT_TRUE(add("too-large", 1025).empty());
    EXPECT_TRUE(std::filesystem::exists(first));
    EXPECT_TRUE(std::filesystem::exists(third));
    EXPECT_TRUE(std::filesystem::exists(fourth));
    EXPECT_EQ(sync.cache_stats().get().total_bytes, 900u);
}
TEST_F(EmbeddedMemory, SqlitePruningSubtractsOnlyRemovedIndexFromCoverage) {
    auto config = configuration();
    config["max_history_messages"] = 3;
    {
        SqliteSync sync(auth, events, config, session);
        seed(sync, 1);
        sync.store_media("message-1", "assistant_tts", {std::byte{}}, "wav").get();
        seed(sync, 2);
        seed(sync, 3);
        seed(sync, 9);
    }
    const auto directory = root / sync_core::AccountScope{auth->server_url(), "history-embedded", "luotianyi"}.key();
    sqlite3* raw{};
    ASSERT_EQ(sqlite3_open_v2((directory / "cache.db").c_str(), &raw, SQLITE_OPEN_READONLY, nullptr), SQLITE_OK);
    std::unique_ptr<sqlite3, decltype(&sqlite3_close)> db(raw, sqlite3_close);
    Statement rows(raw, "SELECT lo,hi FROM coverage ORDER BY lo");
    sync_contract::Coverage ranges;
    while (rows.step())
        ranges.emplace_back(rows.number(0), rows.number(1));
    EXPECT_EQ(ranges, (sync_contract::Coverage{{0, 1}, {2, 3}, {8, 9}}));
}
TEST_F(EmbeddedMemory, SqliteReleasesConfirmedBodyAndReopensCompactSemanticReceipt) {
    {
        SqliteSync sync(auth, events, configuration(), session);
        seed(sync);
        check_pending(sync);
    }
    SqliteSync reopened(auth, events, configuration(), session);
    const auto rows = reopened.list_pending().get();
    ASSERT_EQ(rows.size(), 2u);
    EXPECT_TRUE(rows.front().body.is_null());
    EXPECT_TRUE(rows.front().receipt.at("ok").get<bool>());
    PendingRequest duplicate{"image",
                             "epoch",
                             {{"type", "user_image"},
                              {"payload", {{"image_base64", std::string(1000, 'A')}, {"image_client_path", "/third"}}}},
                             nullptr};
    EXPECT_NO_THROW(reopened.put_pending(duplicate).get());
    duplicate.body["payload"]["image_base64"] = "changed";
    EXPECT_THROW(reopened.put_pending(duplicate).get(), std::invalid_argument);
}
TEST_F(EmbeddedMemory, SqliteMediaCountAdmissionUsesLruAndRejectsOnlyProtectedCapacity) {
    auto config = configuration();
    config["limit_mib"] = 1;
    config["max_media_files"] = 2;
    SqliteSync sync(auth, events, config, session);
    seed(sync);
    const auto protected_path = sync.store_media("tts", "assistant_tts", std::vector<std::byte>(256), "wav").get();
    const auto first = sync.store_media("first", "image", std::vector<std::byte>(256), "png").get();
    ASSERT_FALSE(first.empty());
    const auto second = sync.store_media("second", "user_audio", std::vector<std::byte>(256), "m4a").get();
    ASSERT_FALSE(second.empty());
    EXPECT_FALSE(std::filesystem::exists(first));
    EXPECT_TRUE(std::filesystem::exists(protected_path));
    const auto second_tts = sync.store_media("second-tts", "assistant_tts", std::vector<std::byte>(256), "wav").get();
    ASSERT_FALSE(second_tts.empty());
    EXPECT_FALSE(std::filesystem::exists(second));
    EXPECT_THROW(sync.store_media("third-tts", "assistant_tts", {std::byte{}}, "wav").get(), std::length_error);
    EXPECT_THROW(sync.store_media("third-image", "image", {std::byte{}}, "png").get(), std::length_error);
    EXPECT_TRUE(std::filesystem::exists(protected_path));
    EXPECT_TRUE(std::filesystem::exists(second_tts));
    sync.set_cache_quota_mib(0).get();
    EXPECT_THROW(sync.store_media("over-quota", "assistant_tts", {std::byte{}}, "wav").get(), std::length_error);
    EXPECT_EQ(sync.cache_stats().get().assistant_tts.files, 2u);
}
TEST_F(EmbeddedMemory, SqlitePendingHistoryProtectionCannotExceedHardCountLimit) {
    auto config = configuration();
    config["max_pending_requests"] = 4;
    config["max_history_messages"] = 2;
    config["history_retention_count"] = 1;
    {
        SqliteSync sync(auth, events, config, session);
        seed(sync);
        for (int index = 1; index <= 4; ++index) {
            sync.put_pending(
                    {"pending-" + std::to_string(index),
                     "epoch",
                     {{"type", "user_text"}, {"payload", {{"message_uuid", "message-" + std::to_string(index)}}}},
                     nullptr})
                .get();
            if (index > 1)
                seed(sync, index);
        }
        EXPECT_EQ(sync.list_pending().get().size(), 4u);
    }
    config["max_history_messages"] = 16;
    SqliteSync reopened(auth, events, config, session);
    const auto history = reopened.cached_history(0, 99).get();
    ASSERT_EQ(history.size(), 2u);
    EXPECT_EQ(history.front().uuid, "message-3");
    EXPECT_EQ(history.back().uuid, "message-4");
    EXPECT_EQ(reopened.list_pending().get().size(), 4u);
}
TEST_F(EmbeddedMemory, SqliteTtsHistoryProtectionCannotExceedHardByteLimit) {
    auto config = configuration();
    config["max_history_messages"] = 16;
    config["history_retention_count"] = 1;
    {
        SqliteSync sync(auth, events, config, session);
        seed(sync);
        for (int index = 1; index <= 8; ++index) {
            sync.store_media("message-" + std::to_string(index), "assistant_tts", {std::byte{}}, "wav").get();
            seed(sync, index, 1000);
        }
        EXPECT_EQ(sync.cache_stats().get().assistant_tts.files, 8u);
    }
    // 放大读取预算后重新打开，验证正文已在磁盘裁剪，而非只被读取窗口隐藏。
    config["max_history_bytes"] = 16384;
    SqliteSync reopened(auth, events, config, session);
    const auto history = reopened.cached_history(0, 99).get();
    EXPECT_FALSE(history.empty());
    EXPECT_LE(history.size(), 3u);
    EXPECT_EQ(reopened.cache_stats().get().assistant_tts.files, 8u);
}
TEST_F(EmbeddedMemory, ExecutorCountsRunningRequestAndReturnsCapacityErrorsInFuture) {
    bounded::Executor executor(4096);
    std::promise<void> release, entered;
    auto ready = release.get_future().share();
    auto running = executor.submit(
        [&] {
            entered.set_value();
            ready.wait();
        },
        3000);
    entered.get_future().wait();
    auto rejected = executor.submit(
        [] {
        },
        2048);
    EXPECT_THROW(rejected.get(), std::length_error);
    release.set_value();
    running.get();
    EXPECT_NO_THROW(executor
                        .submit(
                            [] {
                            },
                            2048)
                        .get());
    executor.stop();
    EXPECT_THROW(executor.submit([] {
    }),
                 std::runtime_error);
    EXPECT_THROW(executor.submit(
                     [] {
                     },
                     8192),
                 std::runtime_error);
}
template <class Backend>
void pending_snapshot_leases(const std::shared_ptr<EmbeddedAuth>& auth, EventBus& events,
                             const std::shared_ptr<auth_session::State>& session,
                             const std::filesystem::path& root) {
    // Defaults reproduce the old 9 MiB reservation even though there is only one tiny row.
    Backend sync(auth, events, {{"data_dir", root.string()}, {"cache_dir", root.string()}}, session);
    ChatMessageItem item;
    item.uuid = "seed";
    item.role = "assistant";
    item.chat_index = 1;
    sync.apply_committed_message("epoch", 1, item).get();
    sync.put_pending({"small", "epoch", {{"type", "user_text"}}, nullptr}).get();
    auto first = sync.list_pending().share();
    auto second = sync.list_pending().share();
    ASSERT_EQ(first.wait_for(3s), std::future_status::ready);
    ASSERT_NO_THROW(EXPECT_EQ(first.get().size(), 1u));
    ASSERT_EQ(second.wait_for(3s), std::future_status::ready);
    // Both completed futures must coexist, including the results and their leases.
    EXPECT_EQ(first.get().size(), 1u);
    EXPECT_EQ(second.get().size(), 1u);
    first = {};
    second = {};
    sync.remove_pending("small").get();
    constexpr std::size_t payload_bytes = 192 * 1024;
    constexpr std::size_t request_count = 32;
    for (std::size_t index = 0; index < request_count; ++index)
        sync.put_pending({"large-" + std::to_string(index), "epoch",
                          {{"type", "user_text"}, {"payload", std::string(payload_bytes, 'x')}}, nullptr}).get();
    auto large = sync.list_pending().share();
    ASSERT_EQ(large.wait_for(5s), std::future_status::ready);
    ASSERT_NO_THROW(EXPECT_EQ(large.get().size(), request_count));
    // A FIFO fence proves that the worker has finished the successful result and
    // released parser temporaries, while its future retains more than half the budget.
    EXPECT_NO_THROW(sync.cache_stats().get());
    auto rejected = sync.list_pending();
    ASSERT_EQ(rejected.wait_for(5s), std::future_status::ready);
    // Keep this failed future alive too: failure must release partially built rows.
    EXPECT_NO_THROW(sync.cache_stats().get());
    large = {};
    auto recovered = sync.list_pending();
    ASSERT_EQ(recovered.wait_for(5s), std::future_status::ready);
    std::vector<PendingRequest> rows;
    ASSERT_NO_THROW(rows = recovered.get());
    ASSERT_EQ(rows.size(), request_count);
    EXPECT_EQ(rows.front().body.at("payload").get_ref<const std::string&>().size(), payload_bytes);
    EXPECT_THROW(rejected.get(), std::length_error);
}
TEST_F(EmbeddedMemory, MemoryPendingSnapshotsReserveActualResultsAndReleaseLeases) {
    pending_snapshot_leases<MemorySync>(auth, events, session, root);
}
TEST_F(EmbeddedMemory, SqlitePendingSnapshotsReserveActualResultsAndReleaseLeases) {
    pending_snapshot_leases<SqliteSync>(auth, events, session, root);
}
TEST_F(EmbeddedMemory, SqliteRecoveryRejectsDenseJsonBeforeAllocatingDom) {
    const Json config{{"data_dir", root.string()}, {"cache_dir", root.string()}};
    {
        SqliteSync sync(auth, events, config, session);
        seed(sync);
        sync.put_pending({"dense", "epoch", {{"type", "user_text"}}, nullptr}).get();
    }
    const auto directory = root / sync_core::AccountScope{auth->server_url(), "history-embedded", "luotianyi"}.key();
    sqlite3* database{};
    ASSERT_EQ(sqlite3_open_v2((directory / "cache.db").c_str(), &database, SQLITE_OPEN_READWRITE, nullptr), SQLITE_OK);
    {
        // Emulate a manually altered row whose stored size understates its
        // node cost. The length scan may admit the text; the DOM bound must reject.
        std::string body;
        body.reserve(700000);
        body = "[0";
        for (int index = 0; index < 100000; ++index)
            body += ",0";
        body += "]";
        Statement update(database, "UPDATE pending SET body=? WHERE request_id='dense'");
        update.bind(1, body);
        update.step();
    }
    sqlite3_close(database);
    SqliteSync reopened(auth, events, config, session);
    auto rejected = reopened.list_pending();
    ASSERT_EQ(rejected.wait_for(3s), std::future_status::ready);
    // Removal remains available even while the failed recovery future is retained.
    EXPECT_NO_THROW(reopened.remove_pending("dense").get());
    EXPECT_TRUE(reopened.list_pending().get().empty());
    EXPECT_THROW(rejected.get(), std::length_error);
}
TEST_F(EmbeddedMemory, DynamicExecutorRetainsCompletedResultsAndReleasesFailedGrowth) {
    bounded::Executor executor(4096);
    auto first = executor.submit_dynamic([](const auto& reserve) {
        reserve(3000);
        return std::string(2000, 'x');
    }).share();
    ASSERT_EQ(first.wait_for(2s), std::future_status::ready);
    ASSERT_NO_THROW(EXPECT_EQ(first.get().size(), 2000u));
    auto rejected = executor.submit_dynamic([](const auto& reserve) {
        reserve(2048);
        return std::string(1000, 'x');
    });
    ASSERT_EQ(rejected.wait_for(2s), std::future_status::ready);
    first = {};
    auto recovered = executor.submit_dynamic([](const auto& reserve) {
        reserve(3000);
        return 7;
    });
    EXPECT_EQ(recovered.get(), 7);
    EXPECT_THROW(rejected.get(), std::length_error);
}
TEST_F(EmbeddedMemory, StoppedSyncBackendsRejectCallsSynchronously) {
    MemorySync memory(auth, events, configuration(), session);
    SqliteSync sqlite(auth, events, configuration(), session);
    memory.stop();
    sqlite.stop();
    EXPECT_THROW(memory.fetch_page(1, 1), std::runtime_error);
    EXPECT_THROW(sqlite.fetch_page(1, 1), std::runtime_error);
    auth->logged_in = false;
    // Stop precedes missing credentials, invalid arguments and oversized payloads.
    for (ISyncService* sync : {static_cast<ISyncService*>(&memory), static_cast<ISyncService*>(&sqlite)}) {
        EXPECT_THROW(sync->synchronize(), std::runtime_error);
        EXPECT_THROW(sync->cached_history(-1, 0), std::runtime_error);
        EXPECT_THROW(sync->apply_committed_message("", -1, {}), std::runtime_error);
        EXPECT_THROW(sync->put_pending({}), std::runtime_error);
        EXPECT_THROW(sync->confirm_pending("", nullptr), std::runtime_error);
        EXPECT_THROW(sync->list_pending(), std::runtime_error);
        EXPECT_THROW(sync->remove_pending(""), std::runtime_error);
        EXPECT_THROW(sync->store_media("", "invalid", {}, ""), std::runtime_error);
        EXPECT_THROW(sync->get_media_path("", "invalid"), std::runtime_error);
        EXPECT_THROW(sync->fetch_media_if_needed("", "invalid"), std::runtime_error);
        EXPECT_THROW(sync->cache_stats(), std::runtime_error);
        EXPECT_THROW(sync->set_cache_quota_mib(UINT64_MAX), std::runtime_error);
        EXPECT_THROW(sync->prune_cache("invalid"), std::runtime_error);
    }
}
TEST_F(EmbeddedMemory, PlaybackIncludesActiveChunkAndRecordingFailureIsVisible) {
    audio::detail::AudioService audio(events,
                {{"backend", "virtual"},
                 {"max_playback_bytes", 65536},
                 {"max_recording_bytes", 32000},
                 {"max_virtual_capture_bytes", 4096}});
    std::promise<void> active, release;
    auto released = release.get_future().share();
    std::atomic<bool> signalled{};
    auto lip = events.subscribe<LipSyncFrameEvent>([&](const auto& event) {
        if (event.rms > 0 && !signalled.exchange(true)) {
            active.set_value();
            released.wait();
        }
    });
    audio.play_pcm_stream_chunk("active", std::vector<std::byte>(65536, std::byte{1}), 16000, 1, false);
    const auto active_state = active.get_future().wait_for(2s);
    if (active_state != std::future_status::ready) {
        release.set_value();
        FAIL() << "playback worker did not reach active chunk";
    }
    EXPECT_THROW(audio.play_pcm_stream_chunk("next", std::vector<std::byte>(2), 16000, 1, false), std::length_error);
    release.set_value();
    audio.flush_playback();
    audio.start_recording(16000);
    audio.inject_input_pcm(std::vector<std::byte>(32000), 16000);
    audio.inject_input_pcm(std::vector<std::byte>(320), 16000);
    EXPECT_THROW(audio.stop_recording(), std::length_error);
    audio.start_recording(16000);
    audio.inject_input_pcm(std::vector<std::byte>(32000), 16000);
    EXPECT_EQ(audio.stop_recording().size(), 32000u);
    std::vector<std::size_t> callback_bytes;
    ASSERT_TRUE(audio.try_start_capture("probe", 16000, 1, [&](std::span<const std::byte> bytes) {
        callback_bytes.push_back(bytes.size());
    }));
    audio.inject_input_pcm(std::vector<std::byte>(3200), 16000);
    audio.stop_capture_for_owner("probe");
    ASSERT_EQ(callback_bytes.size(), 10u);
    for (const auto bytes : callback_bytes)
        EXPECT_EQ(bytes, 320u);
}
class NonStreamingCodec final : public IAudioCodecService {
  public:
    EncodedAudio encode_pcm_to_m4a(std::span<const std::byte>, int, int) override {
        throw std::logic_error("unused");
    }
    DecodedAudio decode_file_to_pcm(const std::string&, int, int) override {
        throw std::logic_error("unused");
    }
    std::vector<std::byte> resample_pcm(std::span<const std::byte>, int, int, int, int) override {
        throw std::logic_error("unused");
    }
};
TEST(ReplayCapabilities, RejectsMissingStreamingExtensionWithoutDecoding) {
    ServiceRegistry services;
    services.register_service<IAudioCodecService>(std::make_shared<NonStreamingCodec>());
    EXPECT_FALSE(services.find<IStreamingAudioDecoderService>());
    ReplayModule module;
    const auto dependencies = module.manifest().service_dependencies;
    EXPECT_TRUE(std::any_of(dependencies.begin(), dependencies.end(), [](const auto& dependency) {
        return dependency.service_id == IStreamingAudioDecoderService::kServiceId && dependency.required;
    }));
}
class GeneratedStreamingCodec final : public IStreamingAudioDecoderService {
  public:
    std::atomic<bool> cancelled_seen{};
    std::size_t blocks = 256;
    void
    decode_stream(const std::string&, int, int, const std::function<bool()>& cancelled, const Sink& sink) override {
        std::vector<std::byte> chunk(65536);
        for (std::size_t index = 0; index < blocks; ++index) {
            if (cancelled()) {
                cancelled_seen = true;
                throw std::runtime_error("replay cancelled");
            }
            sink(chunk, 192000, 8, blocks * 65536.0 / (192000 * 16));
        }
    }
};
TEST_F(EmbeddedMemory, ReplayStreamsBeyondExecutorLimitAndPropagatesCancellation) {
    auto sync = std::make_shared<MemorySync>(auth, events, configuration(), session);
    seed(*sync);
    sync->store_media("tts", "assistant_tts", {std::byte{}}, "wav").get();
    auto audio =
        std::make_shared<audio::detail::AudioService>(events, Json{{"backend", "virtual"}, {"max_virtual_capture_bytes", 4096}});
    auto codec = std::make_shared<GeneratedStreamingCodec>();
    ReplayService replay(audio, sync, codec, events);
    auto completion = events.subscribe<AudioPlaybackStateEvent>([&](const auto& event) {
        replay.playback_terminal(event);
    });
    auto started = replay.play_message_audio("tts", "assistant_tts");
    ASSERT_EQ(started.wait_for(2s), std::future_status::ready);
    ASSERT_NO_THROW(started.get());
    const auto deadline = std::chrono::steady_clock::now() + 15s;
    while (replay.status().state != "idle" && std::chrono::steady_clock::now() < deadline)
        std::this_thread::sleep_for(10ms);
    EXPECT_EQ(replay.status().state, "idle");
    EXPECT_GT(replay.status().duration_ms, 5000);
    EXPECT_LE(audio->captured_playback_bytes().size(), 4096u);
    replay.play_message_audio("tts", "assistant_tts").get();
    replay.stop();
    const auto cancelled_deadline = std::chrono::steady_clock::now() + 2s;
    while (!codec->cancelled_seen && std::chrono::steady_clock::now() < cancelled_deadline)
        std::this_thread::sleep_for(10ms);
    EXPECT_TRUE(codec->cancelled_seen);
    replay.shutdown();
}
} // 匿名命名空间
