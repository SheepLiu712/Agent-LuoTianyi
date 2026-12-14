#include "store.hpp"
namespace agentluo::sync_core::memory {
void Store::remove_file(const Medium& medium) {
    std::error_code error;
    std::filesystem::remove(medium.path_, error);
    if (error)
        throw std::runtime_error("cannot remove memory media cache file: " + error.message());
}
std::string Store::media_path(const std::string& uuid, const std::string& purpose) {
    Medium* best = nullptr;
    bool assistant = false;
    for (const auto& [index, item] : messages_) {
        (void)index;
        if (item.at("uuid") == uuid && sync_contract::optional_string(item, "source") != "user")
            assistant = true;
    }
    for (auto& medium : media_)
        if (medium.scope_ == scope_ && medium.uuid_ == uuid && medium.purpose_ == purpose &&
            (medium.epoch_ == epoch_ || (purpose == "assistant_tts" && assistant)) &&
            (!best || medium.used_ > best->used_))
            best = &medium;
    if (!best)
        return {};
    // 下载媒体只保留文件，被外部删除后由 fetch 重新下载；本地媒体仍可重建。
    if (!std::filesystem::is_regular_file(best->path_) && best->file_bytes_) {
        media_.erase(media_.begin() + (best - media_.data()));
        return {};
    }
    if (!std::filesystem::is_regular_file(best->path_)) {
        AtomicFile file(best->path_);
        file.write({reinterpret_cast<const char*>(best->bytes_.data()), best->bytes_.size()});
        file.commit();
    }
    best->used_ = ++access_clock_;
    return best->path_;
}
void Store::prune_cache(const std::string& scope) {
    for (auto iterator = media_.begin(); iterator != media_.end();) {
        if (iterator->scope_ == scope_ && iterator->purpose_ != "assistant_tts" &&
            (scope == "all" || iterator->purpose_ == scope)) {
            remove_file(*iterator);
            iterator = media_.erase(iterator);
        } else
            ++iterator;
    }
}
MediaCacheStats Store::cache_stats() {
    MediaCacheStats stats;
    stats.quota_mib = config.quota_bytes / sync_wire::kBytesPerMib;
    for (const auto& medium : media_) {
        if (medium.scope_ != scope_)
            continue;
        auto& usage = medium.purpose_ == "image"        ? stats.image
                      : medium.purpose_ == "user_audio" ? stats.user_audio
                                                        : stats.assistant_tts;
        ++usage.files;
        usage.bytes += medium.size_bytes();
    }
    stats.total_bytes = stats.image.bytes + stats.user_audio.bytes + stats.assistant_tts.bytes;
    return stats;
}
void Store::evict() {
    std::size_t count{}, bytes{};
    for (const auto& medium : media_) {
        if (medium.scope_ != scope_)
            continue;
        ++count;
        bytes += medium.retained_bytes();
    }
    while (bytes > config.quota_bytes || count > config.limits.media_count) {
        auto victim = media_.end();
        for (auto it = media_.begin(); it != media_.end(); ++it)
            if (it->scope_ == scope_ && it->purpose_ != "assistant_tts" &&
                (victim == media_.end() || it->used_ < victim->used_))
                victim = it;
        if (victim == media_.end())
            break;
        remove_file(*victim);
        bytes -= victim->retained_bytes();
        --count;
        media_.erase(victim);
    }
}
std::string Store::publish_media(MediaWrite write) {
    Medium next{write.uuid,
                write.purpose,
                epoch_,
                write.path,
                scope_,
                std::move(write.bytes),
                ++access_clock_,
                write.downloaded_bytes};
    std::vector<std::size_t> candidates;
    std::size_t bytes = next.retained_bytes(), count = 1;
    std::optional<std::size_t> previous;
    for (std::size_t i = 0; i < media_.size(); ++i) {
        const auto& medium = media_[i];
        if (medium.scope_ != scope_)
            continue;
        if (medium.uuid_ == next.uuid_ && medium.purpose_ == next.purpose_ && medium.epoch_ == epoch_) {
            previous = i;
            continue;
        }
        bytes += medium.retained_bytes();
        ++count;
        if (medium.purpose_ != "assistant_tts")
            candidates.push_back(i);
    }
    std::sort(candidates.begin(), candidates.end(), [&](auto a, auto b) {
        return media_[a].used_ < media_[b].used_;
    });
    std::size_t needed{};
    while (bytes > config.quota_bytes || count > config.limits.media_count) {
        if (needed == candidates.size()) {
            if (next.purpose_ == "assistant_tts")
                throw std::length_error("MEMORY_BUDGET_EXCEEDED: protected media");
            return {};
        }
        bytes -= media_[candidates[needed++]].retained_bytes();
        --count;
    }
    candidates.resize(needed);
    std::sort(candidates.rbegin(), candidates.rend());
    if (!previous)
        media_.reserve(media_.size() + 1);
    write.file->commit();
    if (previous) {
        auto& old = media_[*previous];
        if (old.path_ != write.path)
            remove_file(old);
        old = std::move(next);
    } else
        media_.push_back(std::move(next));
    for (auto index : candidates) {
        remove_file(media_[index]);
        media_.erase(media_.begin() + index);
    }
    return write.path;
}

} // namespace agentluo::sync_core::memory
