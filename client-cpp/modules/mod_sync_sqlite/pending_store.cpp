#include "store.hpp"
namespace agentluo::sync_core::sqlite {
void Store::remember_confirmed(const PendingRequest& request, const std::string& semantics) {
    Statement statement(database_, "INSERT INTO pending_semantics VALUES(?,?,?) ON CONFLICT(request_hash) DO NOTHING");
    statement.bind(1, storage::hash(request.request_id));
    statement.bind(2, storage::hash(request.epoch));
    statement.bind(3, semantics);
    statement.step();
    exec("DELETE FROM pending_semantics WHERE rowid NOT IN "
         "(SELECT rowid FROM pending_semantics ORDER BY rowid DESC LIMIT 4096)");
}
void Store::save_pending_size(const PendingRequest& request) {
    Statement statement(database_,
                        "INSERT INTO pending_sizes VALUES(?,?) ON CONFLICT(request_id) "
                        "DO UPDATE SET bytes=excluded.bytes");
    statement.bind(1, request.request_id);
    statement.bind(2, static_cast<std::int64_t>(sync_budget::request_bytes(request)));
    statement.step();
}
void Store::trim_confirmed() {
    for (;;) {
        std::int64_t count{}, bytes{};
        {
            Statement statement(database_,
                                "SELECT COUNT(*),COALESCE(SUM(s.bytes),0) FROM pending p "
                                "JOIN pending_sizes s USING(request_id) WHERE p.receipt!='null'");
            if (statement.step()) {
                count = statement.number(0);
                bytes = statement.number(1);
            }
        }
        if (count <= static_cast<std::int64_t>(config.limits.confirmed_count) &&
            bytes <= static_cast<std::int64_t>(config.limits.confirmed_bytes))
            break;
        exec("DELETE FROM pending WHERE rowid IN (SELECT p.rowid FROM pending p "
             "JOIN pending_sizes s USING(request_id) WHERE receipt!='null' ORDER BY p.rowid LIMIT 1)");
    }
    exec("DELETE FROM pending_sizes WHERE request_id NOT IN (SELECT request_id FROM pending)");
}
void Store::check_pending_capacity(std::size_t incoming_bytes, std::size_t incoming_count) {
    Statement statement(database_,
                        "SELECT COUNT(*),COALESCE(SUM(s.bytes),0) FROM pending p "
                        "JOIN pending_sizes s USING(request_id) WHERE p.receipt='null'");
    statement.step();
    if (incoming_bytes > config.limits.pending_bytes ||
        statement.number(1) > static_cast<std::int64_t>(config.limits.pending_bytes - incoming_bytes) ||
        statement.number(0) + static_cast<std::int64_t>(incoming_count) >
            static_cast<std::int64_t>(config.limits.pending_count))
        throw std::length_error("MEMORY_BUDGET_EXCEEDED: pending requests");
}
void Store::save_pending(PendingRequest request, const std::string& semantics) {
    Transaction transaction(*this);
    {
        Statement statement(database_,
                            "SELECT epoch,body,receipt='null',"
                            "LENGTH(CAST(body AS BLOB)) FROM pending WHERE request_id=?");
        statement.bind(1, request.request_id);
        if (statement.step()) {
            if (statement.text(0) != request.epoch)
                throw std::invalid_argument("pending request identity conflict");
            if (statement.number(2)) {
                if (statement.number(3) > static_cast<std::int64_t>(config.limits.pending_bytes))
                    throw std::length_error("MEMORY_BUDGET_EXCEEDED: pending identity");
                if (sync_budget::semantics_hash(Json::parse(statement.text(1))) != semantics)
                    throw std::invalid_argument("pending request identity conflict");
                return;
            }
        }
    }
    {
        Statement statement(database_, "SELECT epoch_hash,semantics_hash FROM pending_semantics WHERE request_hash=?");
        statement.bind(1, storage::hash(request.request_id));
        if (statement.step()) {
            if (statement.text(0) != storage::hash(request.epoch) || statement.text(1) != semantics)
                throw std::invalid_argument("pending request identity conflict");
            return;
        }
    }
    if (request.receipt.is_null())
        check_pending_capacity(sync_budget::request_bytes(request), 1);
    if (!request.receipt.is_null()) {
        remember_confirmed(request, semantics);
        request.body = nullptr;
    }
    {
        Statement statement(database_, "INSERT INTO pending(request_id,epoch,body,receipt) VALUES(?,?,?,?)");
        statement.bind(1, request.request_id);
        statement.bind(2, request.epoch);
        statement.bind(3, request.body.dump());
        statement.bind(4, request.receipt.dump());
        statement.step();
    }
    save_pending_size(request);
    trim_confirmed();
    transaction.commit();
    evict();
}
void Store::record_receipt(const std::string& id, const std::string& epoch, const Json& receipt) {
    PendingRequest request;
    {
        Statement statement(database_,
                            "SELECT epoch,body,receipt='null',"
                            "LENGTH(CAST(body AS BLOB)) FROM pending WHERE request_id=?");
        statement.bind(1, id);
        if (!statement.step() || !statement.number(2) || statement.text(0) != epoch)
            return;
        if (statement.number(3) > static_cast<std::int64_t>(config.limits.pending_bytes))
            throw std::length_error("MEMORY_BUDGET_EXCEEDED: pending confirmation");
        if (receipt.is_null())
            throw std::invalid_argument("pending receipt must not be null");
        request = {id, statement.text(0), Json::parse(statement.text(1)), receipt};
    }
    remember_confirmed(request, sync_budget::semantics_hash(request.body));
    request.body = nullptr;
    {
        Statement statement(database_, "UPDATE pending SET receipt=?,body='null' WHERE request_id=?");
        statement.bind(1, receipt.dump());
        statement.bind(2, id);
        statement.step();
    }
    save_pending_size(request);
}
void Store::confirm_pending(const std::string& id, const Json& receipt) {
    Transaction tx(*this);
    record_receipt(id, epoch_, receipt);
    trim_confirmed();
    tx.commit();
    evict();
}
void Store::mark_stale(const std::string& epoch) {
    for (;;) {
        Statement row(
            database_,
            "SELECT request_id,epoch FROM pending WHERE epoch!=? AND receipt='null' LIMIT 1");
        row.bind(1, epoch);
        if (!row.step())
            break;
        record_receipt(row.text(0), row.text(1), stale_receipt(row.text(1)));
    }
    trim_confirmed();
}
std::vector<PendingRequest> Store::list_pending(std::size_t base_bytes, const Reserve& reserve) {
    check_pending_capacity();
    trim_confirmed();
    std::vector<PendingRequest> rows;

    std::size_t retained_bytes{}, count{};
    {
        Statement totals(database_, "SELECT COUNT(*) FROM pending");
        totals.step();
        count = static_cast<std::size_t>(totals.number(0));
    }
    if (count > config.limits.pending_count + config.limits.confirmed_count)
        throw std::length_error("MEMORY_BUDGET_EXCEEDED: pending recovery count");
    const auto vector_bytes = count * sizeof(PendingRequest);
    reserve(base_bytes + vector_bytes);
    rows.reserve(count);
    // Read lengths first: no body text, parser scratch or DOM is allocated
    // before its reservation. Stream one row at a time, then retain only
    // the measured result cost in the completed future.
    Statement sizes(database_,
                    "SELECT rowid,LENGTH(CAST(request_id AS BLOB)),"
                    "LENGTH(CAST(epoch AS BLOB)),LENGTH(CAST(body AS BLOB)),"
                    "LENGTH(CAST(receipt AS BLOB)) FROM pending ORDER BY rowid");
    while (sizes.step()) {
        if (rows.size() >= count)
            throw std::length_error("MEMORY_BUDGET_EXCEEDED: pending recovery snapshot changed");
        if (sizes.number(1) > 256 || sizes.number(2) > 256 ||
            sizes.number(3) > static_cast<std::int64_t>(config.limits.pending_bytes) ||
            sizes.number(4) > static_cast<std::int64_t>(config.limits.confirmed_bytes))
            throw std::length_error("MEMORY_BUDGET_EXCEEDED: pending recovery row");
        const auto input_bytes =
            static_cast<std::size_t>(sizes.number(1) + sizes.number(2) + sizes.number(3) + sizes.number(4));
        const auto current = base_bytes + vector_bytes + retained_bytes;
        reserve(current + input_bytes + 1024);
        {
            Statement statement(database_, "SELECT request_id,epoch,body,receipt FROM pending WHERE rowid=?");
            statement.bind(1, sizes.number(0));
            if (!statement.step())
                throw std::runtime_error("pending row disappeared during recovery");
            const auto body = statement.view(2);
            const auto receipt = statement.view(3);
            const auto bound = sync_budget::parsed_json_bound(body, config.limits.pending_bytes) +
                               sync_budget::parsed_json_bound(receipt, config.limits.pending_bytes) +
                               static_cast<std::size_t>(sizes.number(1) + sizes.number(2)) + 256;
            // Lexer token buffer can grow geometrically up to twice the input.
            reserve(current + bound + 3 * input_bytes + 1024);
            PendingRequest request{statement.text(0), statement.text(1), Json::parse(body), Json::parse(receipt)};
            retained_bytes += sync_budget::request_bytes(request);
            if (retained_bytes > config.limits.pending_bytes + config.limits.confirmed_bytes)
                throw std::length_error("MEMORY_BUDGET_EXCEEDED: pending recovery snapshot");
            rows.push_back(std::move(request));
        }
        reserve(base_bytes + vector_bytes + retained_bytes);
    }
    return rows;
}
void Store::remove_pending(const std::string& id) {
    Transaction tx(*this);
    Statement statement(database_, "DELETE FROM pending WHERE request_id=?");
    statement.bind(1, id);
    statement.step();
    Statement sizes(database_, "DELETE FROM pending_sizes WHERE request_id=?");
    sizes.bind(1, id);
    sizes.step();
    Statement semantics(database_, "DELETE FROM pending_semantics WHERE request_hash=?");
    semantics.bind(1, storage::hash(id));
    semantics.step();
    tx.commit();
}

} // namespace agentluo::sync_core::sqlite
