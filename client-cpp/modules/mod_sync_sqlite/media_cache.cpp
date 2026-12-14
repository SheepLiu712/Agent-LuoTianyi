#include "store.hpp"
namespace agentluo::sync_core::sqlite {
std::string Store::media_path(const std::string& uuid, const std::string& purpose) {

    Statement statement(
        database_,
        "SELECT epoch,path FROM media WHERE uuid=? AND purpose=? AND (epoch=? OR (purpose='assistant_tts' "
        "AND EXISTS(SELECT 1 FROM messages WHERE messages.uuid=media.uuid AND "
        "json_extract(body,'$.source')!='user'))) ORDER BY last_used DESC LIMIT 1");
    statement.bind(1, uuid);
    statement.bind(2, purpose);
    statement.bind(3, epoch_);
    std::string epoch, path;
    if (statement.step()) {
        epoch = statement.text(0);
        path = statement.text(1);
    }
    if (path.empty())
        return {};
    if (!std::filesystem::is_regular_file(path)) {
        Statement del(database_, "DELETE FROM media WHERE uuid=? AND purpose=? AND epoch=?");
        del.bind(1, uuid);
        del.bind(2, purpose);
        del.bind(3, epoch);
        del.step();
        return {};
    }
    Statement touch(database_, "UPDATE media SET last_used=? WHERE uuid=? AND purpose=? AND epoch=?");
    touch.bind(1, ++access_clock_);
    touch.bind(2, uuid);
    touch.bind(3, purpose);
    touch.bind(4, epoch);
    touch.step();
    return path;
}
std::string Store::publish_media(MediaWrite write) {
    const auto& [uuid, purpose, path, bytes, downloaded_bytes, file] = write;
    std::string previous;
    {
        Statement statement(database_, "SELECT path FROM media WHERE uuid=? AND purpose=? AND epoch=?");
        statement.bind(1, uuid);
        statement.bind(2, purpose);
        statement.bind(3, epoch_);
        if (statement.step())
            previous = statement.text(0);
    }
    std::uintmax_t protected_bytes{}, protected_count{};
    {
        Statement statement(database_, "SELECT path,purpose FROM media");
        while (statement.step()) {
            const auto registered_path = statement.text(0);
            if (registered_path == previous)
                continue;
            if (statement.text(1) == "assistant_tts") {
                protected_bytes += file_bytes(registered_path);
                ++protected_count;
            }
        }
    }
    const auto incoming = downloaded_bytes.value_or(bytes.size());
    // 普通媒体可按 LRU 腾出字节与名额；仅已接纳的保护项能阻止准入。
    if (incoming > config.quota_bytes || protected_count >= config.limits.media_count ||
        protected_bytes > config.quota_bytes - incoming)
        throw std::length_error("MEMORY_BUDGET_EXCEEDED: protected media admission");
    bool renamed = false;
    try {
        Transaction transaction(*this);
        Statement statement(
            database_,
            "INSERT INTO media(uuid,purpose,epoch,path,last_used) VALUES(?,?,?,?,?) ON "
            "CONFLICT(uuid,purpose,epoch) DO UPDATE SET path=excluded.path,last_used=excluded.last_used");
        statement.bind(1, uuid);
        statement.bind(2, purpose);
        statement.bind(3, epoch_);
        statement.bind(4, path);
        statement.bind(5, ++access_clock_);
        statement.step();
        file->commit();
        renamed = true;
        transaction.commit();
    } catch (...) {
        // An unsuccessful registration must not leave a newly published orphan.
        // Existing same-path replacements remain associated with the rolled-back row.
        if (renamed && previous != path) {
            std::error_code error;
            std::filesystem::remove(path, error);
        }
        throw;
    }
    if (!previous.empty() && previous != path) {
        std::error_code error;
        std::filesystem::remove(previous, error);
    }
    return path;
}
MediaCacheStats Store::cache_stats() {
    MediaCacheStats stats;
    stats.quota_mib = config.quota_bytes / (sync_wire::kBytesPerMib);
    Statement statement(database_, "SELECT purpose,path FROM media");
    while (statement.step()) {
        const auto purpose = statement.text(0);
        CacheUsage* usage = purpose == "image"           ? &stats.image
                            : purpose == "user_audio"    ? &stats.user_audio
                            : purpose == "assistant_tts" ? &stats.assistant_tts
                                                         : nullptr;
        std::error_code error;
        auto size = std::filesystem::file_size(statement.text(1), error);
        if (usage && !error) {
            ++usage->files;
            usage->bytes += size;
        }
    }
    stats.database_bytes = database_bytes();
    stats.total_bytes = total_bytes();
    return stats;
}
void Store::prune_cache(const std::string& scope) {
    struct Row {
        std::string uuid_, purpose_, epoch_, path_;
    };
    std::vector<Row> rows;
    {
        Statement statement(database_,
                            "SELECT uuid,purpose,epoch,path FROM media WHERE purpose IN ('image','user_audio') AND "
                            "(?='all' OR purpose=?)");
        statement.bind(1, scope);
        statement.bind(2, scope);
        while (statement.step())
            rows.push_back({statement.text(0), statement.text(1), statement.text(2), statement.text(3)});
    }
    for (const auto& row : rows) {
        std::error_code error;
        std::filesystem::remove(row.path_, error);
        if (error)
            throw std::runtime_error("cache file removal failed");
        Statement statement(database_,
                            "DELETE FROM media WHERE uuid=? AND purpose=? AND epoch=? AND purpose!='assistant_tts'");
        statement.bind(1, row.uuid_);
        statement.bind(2, row.purpose_);
        statement.bind(3, row.epoch_);
        statement.step();
    }
}

} // namespace agentluo::sync_core::sqlite
