#include "store.hpp"
namespace agentluo::sync_core::sqlite {
std::uintmax_t Store::file_bytes(const std::filesystem::path& path) {
    std::error_code error;
    const auto bytes = std::filesystem::file_size(path, error);
    return error ? 0 : bytes;
}
std::uintmax_t Store::database_bytes() const {
    const auto file = (root_ / "cache.db").string();
    return file_bytes(file) + file_bytes(file + "-wal") + file_bytes(file + "-shm");
}
std::uintmax_t Store::total_bytes() const {
    auto total = database_bytes();
    // 媒体路径始终由本模块生成，逐文件计数包含孤儿，避免构造全目录路径集合。
    for (const auto& entry : std::filesystem::directory_iterator(media_root_))
        if (entry.is_regular_file())
            total += file_bytes(entry.path());
    return total;
}
void Store::collect_orphans() {
    for (const auto& entry : std::filesystem::directory_iterator(media_root_)) {
        if (!entry.is_regular_file())
            continue;
        {
            Statement registered(database_, "SELECT 1 FROM media WHERE path=? LIMIT 1");
            registered.bind(1, entry.path().string());
            if (registered.step())
                continue;
        }
        std::error_code error;
        std::filesystem::remove(entry.path(), error);
        if (error)
            throw std::runtime_error("cannot remove orphan cache file: " + error.message());
    }
}
void Store::compact() {
    // 仅 DELETE 会增加空闲页或 WAL，需压缩才能释放磁盘空间。
    sqlite3_wal_checkpoint_v2(database_, nullptr, SQLITE_CHECKPOINT_TRUNCATE, nullptr, nullptr);
    exec("VACUUM");
    sqlite3_wal_checkpoint_v2(database_, nullptr, SQLITE_CHECKPOINT_TRUNCATE, nullptr, nullptr);
}
void Store::prune_history(bool for_quota) {
    for (;;) {
        std::int64_t count{}, bytes{};
        {
            Statement statement(database_, "SELECT COUNT(*),COALESCE(SUM(LENGTH(CAST(body AS BLOB))),0) FROM messages");
            if (statement.step()) {
                count = statement.number(0);
                bytes = statement.number(1);
            }
        }
        const bool over_capacity = count > static_cast<std::int64_t>(config.max_messages) ||
                                   bytes > static_cast<std::int64_t>(config.limits.history_bytes);
        if (!over_capacity &&
            (!for_quota || total_bytes() <= config.quota_bytes || count <= static_cast<std::int64_t>(retain_messages_)))
            break;
        const auto target = over_capacity ? config.max_messages : retain_messages_;
        const auto excess = std::max<std::int64_t>(1, count - static_cast<std::int64_t>(target));
        const auto batch = std::min<std::int64_t>(excess, static_cast<std::int64_t>(prune_batch_));
        std::vector<std::int64_t> victims;
        {
            Statement statement(database_,
                                "SELECT m.idx FROM messages m WHERE NOT EXISTS(SELECT 1 FROM media a "
                                "WHERE a.uuid=m.uuid AND a.purpose='assistant_tts') "
                                "AND NOT EXISTS(SELECT 1 FROM pending p WHERE "
                                "p.receipt='null' AND "
                                "(p.request_id=COALESCE(json_extract(m.body,'$.client_request_id'),'') OR "
                                "json_extract(p.body,'$.client_msg_id')=json_extract(m.body,'$.client_request_id') OR "
                                "json_extract(p.body,'$.payload.message_uuid')=m.uuid)) "
                                "ORDER BY CASE WHEN json_type(m.body,'$.timestamp') IN ('real','integer') THEN "
                                "json_extract(m.body,'$.timestamp') ELSE m.idx END ASC,m.idx ASC LIMIT ?");
            statement.bind(1, batch);
            while (statement.step())
                victims.push_back(statement.number(0));
        }
        // 总配额收缩保护关联历史；只有硬正文/条数上限才允许裁剪保护行，
        // 待确认请求与 TTS 文件本身始终独立保留。
        if (victims.empty() && over_capacity) {
            Statement statement(database_, "SELECT idx FROM messages ORDER BY idx ASC LIMIT ?");
            statement.bind(1, batch);
            while (statement.step())
                victims.push_back(statement.number(0));
        }
        if (victims.empty())
            break;
        {
            Transaction transaction(*this);
            for (auto index : victims) {
                Statement statement(database_, "DELETE FROM messages WHERE idx=?");
                statement.bind(1, index);
                statement.step();
                update_coverage({index - 1, index}, true);
            }
            transaction.commit();
        }
        compact();
    }
}
void Store::prune_receipts() {
    while (total_bytes() > config.quota_bytes) {
        std::int64_t count{};
        {
            Statement statement(database_,
                                "SELECT COUNT(*) FROM pending WHERE receipt!='null'");
            if (statement.step())
                count = statement.number(0);
        }
        if (count <= static_cast<std::int64_t>(retain_receipts_))
            break;
        const auto batch = std::min<std::int64_t>(count - static_cast<std::int64_t>(retain_receipts_),
                                                  static_cast<std::int64_t>(prune_batch_));
        {
            Statement statement(
                database_,
                "DELETE FROM pending WHERE rowid IN (SELECT rowid FROM pending WHERE receipt!='null' ORDER BY rowid ASC LIMIT ?)");
            statement.bind(1, batch);
            statement.step();
        }
        compact();
    }
}
void Store::evict() {
    trim_confirmed();
    prune_history();
    collect_orphans();
    struct Entry {
        std::string uuid_, purpose_, epoch_, path_;
    };
    auto media_count = [&] {
        Statement statement(database_, "SELECT COUNT(*) FROM media");
        statement.step();
        return static_cast<std::size_t>(statement.number(0));
    };
    while (total_bytes() > config.quota_bytes || media_count() > config.limits.media_count) {
        Entry row;
        {
            Statement statement(
                database_,
                "SELECT uuid,purpose,epoch,path FROM media WHERE purpose IN ('image','user_audio') ORDER BY "
                "last_used ASC LIMIT 1");
            if (!statement.step())
                break;
            row = {statement.text(0), statement.text(1), statement.text(2), statement.text(3)};
        }
        std::error_code error;
        std::filesystem::remove(row.path_, error);
        if (error)
            throw std::runtime_error("cache eviction failed: " + error.message());
        Statement statement(database_, "DELETE FROM media WHERE uuid=? AND purpose=? AND epoch=?");
        statement.bind(1, row.uuid_);
        statement.bind(2, row.purpose_);
        statement.bind(3, row.epoch_);
        statement.step();
    }
    if (total_bytes() <= config.quota_bytes)
        return;
    compact();
    prune_history(true);
    prune_receipts();
}

} // namespace agentluo::sync_core::sqlite
