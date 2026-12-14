#include "store.hpp"
#include <unistd.h>
namespace agentluo::sync_core::memory {
MemorySync::MemorySync(std::shared_ptr<IAuthService> auth,
                       EventBus& events,
                       const Json& options,
                       std::shared_ptr<auth_session::State> session)
    : SyncService(std::move(auth), events, std::move(session), std::make_unique<Store>(options)) {
}
Store::Store(const Json& options) : HistoryStore(SyncConfig(options, true)) {
    const auto base = options.contains("cache_dir") ? std::filesystem::path(options.at("cache_dir").get<std::string>())
                      : options.contains("runtime_dir")
                          ? std::filesystem::path(options.at("runtime_dir").get<std::string>())
                          : std::filesystem::temp_directory_path();
    std::filesystem::create_directories(base);
    auto pattern = (base / "agentluo-memory-XXXXXX").string();
    const auto* made = ::mkdtemp(pattern.data());
    if (!made)
        throw std::runtime_error("cannot create memory media directory");
    media_root_ = made;
}
Store::~Store() {
    // 未保护媒体的落盘副本与后端同寿命，受保护 TTS 在卸载时仍保留。
    for (const auto& medium : media_)
        if (medium.purpose_ != "assistant_tts") {
            std::error_code error;
            std::filesystem::remove(medium.path_, error);
        }
    std::error_code error;
    std::filesystem::remove(media_root_, error); // 仅删除空目录。
}
void Store::open_account(const AccountScope& account, const std::function<std::string()>&) {
    prune_cache("all");
    // Protected media stay on disk. Keep only metadata for inactive accounts.
    for (auto& medium : media_) {
        medium.file_bytes_ = medium.size_bytes();
        std::vector<std::byte>().swap(medium.bytes_);
    }
    // 不同账号隔离消息、媒体查找与发件箱状态。
    messages_.clear();
    coverage_.clear();
    pending_.clear();
    confirmed_semantics_.clear();
    tombstones_.clear();
    tombstone_order_.clear();
    epoch_.clear();
    history_user_.clear();
    latest_index_ = 0;
    scope_ = account.key();
}
void Store::trim_messages(std::size_t retain_latest, std::int64_t through) {
    std::size_t body_bytes{};
    for (const auto& [index, body] : messages_)
        body_bytes += sync_budget::json_bytes(body) + 64;
    while (messages_.size() > config.max_messages || body_bytes > config.limits.history_bytes) {
        // 媒体和待确认语义独立保存，不能靠保护历史正文绕开字节上限。
        auto victim = messages_.begin();
        if (retain_latest) {
            auto keep_begin = messages_.upper_bound(through);
            for (std::size_t count = 0; count < retain_latest && keep_begin != messages_.begin(); ++count)
                --keep_begin;
            if (victim == keep_begin) {
                auto after_window = messages_.upper_bound(through);
                if (after_window != messages_.end())
                    victim = after_window;
            }
        }
        body_bytes -= sync_budget::json_bytes(victim->second) + 64;
        const auto index = victim->first;
        messages_.erase(victim);

        coverage_ = sync_contract::subtract_coverage(coverage_, {index - 1, index});
    }
}
void Store::set_epoch(const std::string& epoch, std::int64_t latest) {
    if (!epoch_.empty() && epoch_ != epoch) {
        prune_cache("all");
        messages_.clear();
        coverage_.clear();
        for (const auto& pending : pending_)
            if (pending.receipt.is_null() && pending.epoch != epoch)
                record_receipt(pending.request_id, pending.epoch, stale_receipt(pending.epoch));
        trim_confirmed();
    }
    epoch_ = epoch;
    latest_index_ = latest;
}
std::vector<ChatMessageItem>
Store::load_local_window(std::int64_t after_index, std::int64_t through_index, std::size_t count) {
    std::vector<ChatMessageItem> result;
    for (auto iterator = messages_.upper_bound(through_index);
         iterator != messages_.begin() && result.size() < count;) {
        --iterator;
        if (iterator->first <= after_index)
            break;
        result.push_back(sync_contract::message(iterator->second, epoch_));
    }
    std::reverse(result.begin(), result.end());
    return result;
}
void Store::commit_history_page(
    std::span<const Json> items, Range covered, std::int64_t latest, std::size_t count, std::int64_t through) {
    // Stage only the new page. Its internal identity/order was validated by SyncEngine.
    std::map<std::int64_t, Json> staged;
    for (const auto& item : items) {
        const auto index = item.at("index").get<std::int64_t>();
        for (const auto& [other, body] : messages_)
            if ((other == index) != (body.at("uuid") == item.at("uuid")))
                throw std::invalid_argument("message identity/index conflict");
        staged.emplace(index, item);
    }
    auto ranges = sync_contract::merge_coverage(coverage_, covered);
    for (const auto& item : items)
        reconcile_message(item, epoch_);
    trim_confirmed();
    messages_.merge(staged);
    for (auto& [index, replacement] : staged)
        messages_.at(index).swap(replacement);
    coverage_.swap(ranges);
    latest_index_ = latest;
    trim_messages(count, through);
    if (coverage_.size() > config.max_messages + 1)
        coverage_.erase(coverage_.begin(), coverage_.end() - static_cast<std::ptrdiff_t>(config.max_messages + 1));
}

} // namespace agentluo::sync_core::memory
