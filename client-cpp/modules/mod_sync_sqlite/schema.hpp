#pragma once
#include <cstdint>
#include <sqlite3.h>
#include <stdexcept>
#include <string>
#include <string_view>
namespace agentluo::sync_core::sqlite {
class Statement {
    sqlite3* database_;
    sqlite3_stmt* statement_{};

  public:
    Statement(sqlite3* database, const char* sql) : database_(database) {
        if (sqlite3_prepare_v2(database, sql, -1, &statement_, nullptr) != SQLITE_OK)
            throw std::runtime_error(sqlite3_errmsg(database));
    }
    Statement(const Statement&) = delete;
    Statement& operator=(const Statement&) = delete;
    ~Statement() {
        sqlite3_finalize(statement_);
    }
    void bind(int column, const std::string& value) {
        if (sqlite3_bind_text(statement_, column, value.c_str(), static_cast<int>(value.size()), SQLITE_TRANSIENT) !=
            SQLITE_OK)
            throw std::runtime_error(sqlite3_errmsg(database_));
    }
    void bind(int column, std::int64_t value) {
        if (sqlite3_bind_int64(statement_, column, value) != SQLITE_OK)
            throw std::runtime_error(sqlite3_errmsg(database_));
    }
    bool step() {
        int result = sqlite3_step(statement_);
        if (result != SQLITE_ROW && result != SQLITE_DONE)
            throw std::runtime_error(sqlite3_errmsg(database_));
        return result == SQLITE_ROW;
    }
    std::string text(int column) const {
        return std::string(view(column));
    }
    std::int64_t number(int column) const {
        return sqlite3_column_int64(statement_, column);
    }
    std::string_view view(int column) const {
        const auto* value = sqlite3_column_text(statement_, column);
        return value ? std::string_view(reinterpret_cast<const char*>(value), sqlite3_column_bytes(statement_, column))
                     : std::string_view{};
    }
};

} // namespace agentluo::sync_core::sqlite
