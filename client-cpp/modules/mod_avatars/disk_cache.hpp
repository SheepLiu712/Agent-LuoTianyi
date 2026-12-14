#pragma once
#include <agentluo/support/http_client.hpp>
#include <agentluo/kernel/logger.hpp>
#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <fcntl.h>
#include <limits>
#include <optional>
#include <stdexcept>
#include <string>
#include <string_view>
#include <sys/file.h>
#include <unistd.h>
#include <utility>

namespace agentluo::avatars_detail {
// Includes the old current file and one maximum-sized atomic replacement.
constexpr std::uintmax_t kDirectoryBytes = 32 * 1024 * 1024;
constexpr std::size_t kIdentityFiles = 16;

enum class Entry { Other, Identity, Temporary };
inline Entry classify(std::string_view name) {
    const auto suffix = name.find(".avatars.json");
    if (suffix == name.npos || suffix == 0 || suffix > 20 ||
        !std::all_of(name.begin(), name.begin() + suffix, [](char c) { return c >= '0' && c <= '9'; }))
        return Entry::Other;
    const auto tail = name.substr(suffix + std::string_view(".avatars.json").size());
    if (tail.empty())
        return Entry::Identity;
    if (tail.size() == 11 && tail.starts_with(".tmp.") &&
        std::all_of(tail.begin() + 5, tail.end(), [](char c) {
            return (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z');
        }))
        return Entry::Temporary;
    return Entry::Other;
}

// Lock the directory inode, without adding a lock file to a shared host data directory.
// Every avatar reader/writer cooperates; temporary files are stale only under this lock.
class Directory final {
    std::filesystem::path directory_;
    int fd_{-1};

  public:
    explicit Directory(std::filesystem::path directory) : directory_(std::move(directory)) {
        std::filesystem::create_directories(directory_);
        fd_ = ::open(directory_.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
        if (fd_ < 0)
            throw std::runtime_error("cannot open avatar cache directory");
        if (::flock(fd_, LOCK_EX | LOCK_NB) != 0) {
            ::close(fd_);
            fd_ = -1;
            throw std::runtime_error("avatar cache directory lock unavailable (busy or unsupported filesystem)");
        }
    }
    Directory(const Directory&) = delete;
    ~Directory() {
        if (fd_ >= 0)
            ::close(fd_);
    }

    void prepare(const std::filesystem::path& current, std::uintmax_t reserved_bytes = 0) const {
        if (reserved_bytes > kDirectoryBytes)
            throw agentluo::http::CapacityError("avatar cache directory byte limit exceeded");
        bool reported_cleanup = false;
        for (const auto& entry : std::filesystem::directory_iterator(directory_)) {
            const auto kind = classify(entry.path().filename().string());
            if (kind == Entry::Other)
                continue;
            if (!std::filesystem::is_regular_file(entry.symlink_status()))
                throw agentluo::http::CapacityError("avatar cache entry must be a regular file");
            if (kind == Entry::Temporary) {
                if (!std::filesystem::remove(entry.path()))
                    throw std::runtime_error("cannot remove stale avatar cache temporary file");
                reported_cleanup = true;
            }
        }
        if (reported_cleanup)
            agentluo::log(agentluo::LogLevel::Warning, "avatars", "removed stale avatar cache temporary files");

        // Streaming scans bound memory even for large cache directories.
        bool reported_eviction = false;
        for (;;) {
            std::uintmax_t bytes = reserved_bytes;
            std::size_t count = 0;
            bool has_current = false;
            std::optional<std::filesystem::path> oldest;
            std::filesystem::file_time_type oldest_time{};
            for (const auto& entry : std::filesystem::directory_iterator(directory_)) {
                if (classify(entry.path().filename().string()) != Entry::Identity)
                    continue;
                const auto size = entry.file_size();
                if (size > std::numeric_limits<std::uintmax_t>::max() - bytes)
                    throw agentluo::http::CapacityError("avatar cache directory size overflow");
                bytes += size;
                ++count;
                if (entry.path() == current) {
                    has_current = true;
                    continue;
                }
                const auto time = entry.last_write_time();
                if (!oldest || time < oldest_time || (time == oldest_time && entry.path() < *oldest)) {
                    oldest = entry.path();
                    oldest_time = time;
                }
            }
            const auto identities = count + (has_current ? 0 : 1);
            if (bytes <= kDirectoryBytes && identities <= kIdentityFiles)
                return;
            if (!oldest)
                throw agentluo::http::CapacityError(
                    "avatar cache directory limit exceeded; current identity is preserved");
            if (!std::filesystem::remove(*oldest))
                throw std::runtime_error("cannot evict avatar cache identity");
            if (!reported_eviction) {
                agentluo::log(
                    agentluo::LogLevel::Warning, "avatars", "avatar cache directory limit: evicted LRU identities");
                reported_eviction = true;
            }
        }
    }
};
} // namespace agentluo::avatars_detail
