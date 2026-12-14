#include "store.hpp"
namespace agentluo::sync_core::sqlite {
void Store::exec(const char* sql) {
    if (sqlite3_exec(database_, sql, nullptr, nullptr, nullptr) != SQLITE_OK)
        throw std::runtime_error(sqlite3_errmsg(database_));
}
std::string Store::setting(const std::string& key, std::string fallback) {
    Statement statement(database_, "SELECT value FROM settings WHERE key=?");
    statement.bind(1, key);
    return statement.step() ? statement.text(0) : fallback;
}
void Store::save_setting(const std::string& key, const std::string& value) {
    Statement statement(
        database_, "INSERT INTO settings(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value");
    statement.bind(1, key);
    statement.bind(2, value);
    statement.step();
}
void Store::open_database(const std::string& scope) {
    if (sqlite3_open_v2((root_ / "cache.db").c_str(),
                        &database_,
                        SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
                        nullptr) != SQLITE_OK) {
        if (database_) {
            sqlite3_close_v2(database_);
            database_ = nullptr;
        }
        throw std::runtime_error("cannot open cache database");
    }
    sqlite3_busy_timeout(database_, 5000);
    try {
        exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA cache_size=-256;"
             "PRAGMA temp_store=FILE; PRAGMA mmap_size=0;"
             "CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY,value TEXT);"
             "CREATE TABLE IF NOT EXISTS messages(uuid TEXT PRIMARY KEY,idx INTEGER UNIQUE,body TEXT);"
             "CREATE TABLE IF NOT EXISTS coverage(lo INTEGER,hi INTEGER);"
             "CREATE TABLE IF NOT EXISTS media(uuid TEXT,purpose TEXT,epoch TEXT,path TEXT,last_used "
             "INTEGER,PRIMARY KEY(uuid,purpose,epoch));"
             "CREATE TABLE IF NOT EXISTS pending(request_id TEXT PRIMARY KEY,epoch TEXT,body TEXT,receipt TEXT NOT NULL);"
             "CREATE TABLE IF NOT EXISTS pending_semantics(request_hash TEXT PRIMARY KEY,epoch_hash TEXT,"
             "semantics_hash TEXT);"
             "CREATE TABLE IF NOT EXISTS pending_sizes(request_id TEXT PRIMARY KEY,bytes INTEGER NOT NULL);");
        Statement missing_sizes(database_,
                                "SELECT 1 FROM pending p LEFT JOIN pending_sizes s USING(request_id) "
                                "WHERE s.request_id IS NULL LIMIT 1");
        if (missing_sizes.step())
            throw std::runtime_error("pending size index is incomplete");
        epoch_ = setting("history_epoch");
        latest_index_ = std::stoll(setting("latest_index", "0"));
        if (!epoch_.empty()) {
            Transaction tx(*this);
            mark_stale(epoch_);
            tx.commit();
        }
        Statement statement(database_, "SELECT COALESCE(MAX(last_used),0) FROM media");
        if (statement.step())
            access_clock_ = statement.number(0);
        scope_ = scope;
    } catch (...) {
        sqlite3_close_v2(database_);
        database_ = nullptr;
        scope_.clear();
        throw;
    }
}
} // namespace agentluo::sync_core::sqlite
