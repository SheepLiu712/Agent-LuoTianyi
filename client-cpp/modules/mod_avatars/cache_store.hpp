#pragma once
#include "avatar_codec.hpp"
#include "disk_cache.hpp"
#include <agentluo/support/bounded_json_writer.hpp>
#include <agentluo/support/storage_utils.hpp>
#include <filesystem>
#include <fstream>

namespace agentluo::avatars_detail {
inline std::filesystem::path cache_directory(const Json& config) {
    if (config.contains("data_dir"))
        return config.at("data_dir").get<std::string>();
    return storage::home() / ".cache/agentluo-cpp/avatars";
}

inline Json read_cache(const std::filesystem::path& path) {
    const auto size = std::filesystem::file_size(path);
    if (size > kMaximumAvatarResponseBytes)
        throw http::CapacityError("avatar cache byte limit exceeded");
    std::ifstream file(path, std::ios::binary);
    std::string bytes(static_cast<std::size_t>(size), '\0');
    if (!file.read(bytes.data(), static_cast<std::streamsize>(bytes.size())))
        throw std::runtime_error("cannot read avatar cache");
    if (file.peek() != std::char_traits<char>::eof())
        throw http::CapacityError("avatar cache grew while reading");
    return parse(bytes);
}

inline void write_cache(const std::filesystem::path& path, const Json& document) {
    try {
        write_bounded_json(path, document, kMaximumAvatarResponseBytes);
    } catch (const std::length_error&) {
        throw http::CapacityError("avatar serialized cache byte limit exceeded");
    }
}

// 仅由串行工作线程访问。切换身份时先清空旧快照，完整读入后才标记加载成功。
class CacheStore {
    std::filesystem::path directory_;
    std::filesystem::path file_;
    std::string identity_;
    AvatarSnapshot snapshot_;
    std::string sync_token_;

    void persist(AvatarSnapshot& snapshot, const std::string& sync_token) {
        Directory directory(directory_);
        directory.prepare(file_, kMaximumAvatarResponseBytes);
        Json body = {{"identity", identity_}, {"revision", snapshot.revision}, {"sync_token", sync_token}};
        auto& user = body["user"];
        auto& agent = body["agent"];
        // 借用图片节点，避免复制两幅大图。304 写盘失败也必须恢复原快照。
        user.swap(snapshot.user);
        agent.swap(snapshot.agent);
        try {
            write_cache(file_, body);
        } catch (...) {
            user.swap(snapshot.user);
            agent.swap(snapshot.agent);
            throw;
        }
        user.swap(snapshot.user);
        agent.swap(snapshot.agent);
    }

  public:
    explicit CacheStore(const Json& config) : directory_(cache_directory(config)) {}

    const AvatarSnapshot& snapshot() const { return snapshot_; }
    const std::string& sync_token() const { return sync_token_; }

    void load(const auth_session::Snapshot& snapshot) {
        const auto current = snapshot.server + "\n" + snapshot.tokens.user_id;
        if (current == identity_) {
            Directory directory(directory_);
            directory.prepare(file_);
            if (std::filesystem::exists(file_))
                std::filesystem::last_write_time(file_, std::filesystem::file_time_type::clock::now());
            return;
        }
        // 即便缓存校验失败也不能暴露前账号快照；但须保留重试加载，不提前标记成功。
        identity_.clear();
        snapshot_ = {};
        sync_token_.clear();
        std::uint64_t hash = kIdentityHashOffset;
        for (unsigned char character : current) {
            hash ^= character;
            hash *= kIdentityHashPrime;
        }
        file_ = directory_ / (std::to_string(hash) + ".avatars.json");
        Directory directory(directory_);
        directory.prepare(file_);
        if (std::filesystem::exists(file_)) {
            auto body = read_cache(file_);
            if (body.at("identity") == current) {
                auto next = avatar_snapshot(std::move(body));
                sync_token_ = std::move(body.at("sync_token").get_ref<std::string&>());
                snapshot_ = std::move(next);
            }
            std::filesystem::last_write_time(file_, std::filesystem::file_time_type::clock::now());
        }
        identity_ = current;
    }

    void replace(DecodedAvatar next, bool keep_missing_token) {
        if (!next.sync_token && !keep_missing_token)
            next.sync_token.emplace();
        persist(next.snapshot, next.sync_token ? *next.sync_token : sync_token_);
        snapshot_ = std::move(next.snapshot);
        if (next.sync_token)
            sync_token_ = std::move(*next.sync_token);
    }

    void not_modified(std::optional<std::string> token) {
        if (token) {
            persist(snapshot_, *token);
            sync_token_ = std::move(*token);
        }
        snapshot_.not_modified = true;
    }
};
} // namespace agentluo::avatars_detail
