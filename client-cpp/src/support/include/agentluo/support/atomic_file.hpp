/**
 * 依赖 POSIX 文件接口与标准文件系统，提供权限受限、原子替换的临时文件写入器。
 */
#pragma once
#include <cstddef>
#include <cerrno>
#include <cstdlib>
#include <fcntl.h>
#include <filesystem>
#include <stdexcept>
#include <string>
#include <string_view>
#include <sys/stat.h>
#include <unistd.h>
#include <utility>

namespace agentluo {
// 同目录临时文件，权限 0600。传输失败绝不截断目标文件。
class AtomicFile {
    std::filesystem::path destination_;
    std::string temporary_;
    int fd_{-1};

  public:
    explicit AtomicFile(std::filesystem::path destination) : destination_(std::move(destination)) {
        auto parent = destination_.parent_path();
        if (!parent.empty())
            std::filesystem::create_directories(parent);
        temporary_ = destination_.string() + ".tmp.XXXXXX";
        fd_ = ::mkstemp(temporary_.data());
        if (fd_ < 0)
            throw std::runtime_error("cannot create output file");
        if (::fchmod(fd_, 0600) != 0) {
            ::close(fd_);
            ::unlink(temporary_.c_str());
            throw std::runtime_error("chmod failed");
        }
    }
    AtomicFile(const AtomicFile&) = delete;
    AtomicFile& operator=(const AtomicFile&) = delete;
    ~AtomicFile() {
        if (fd_ >= 0)
            ::close(fd_);
        if (!temporary_.empty())
            ::unlink(temporary_.c_str());
    }
    void write(std::string_view bytes) {
        while (!bytes.empty()) {
            auto n = ::write(fd_, bytes.data(), bytes.size());
            if (n < 0 && errno == EINTR)
                continue;
            if (n <= 0)
                throw std::runtime_error("file write failed");
            bytes.remove_prefix(static_cast<std::size_t>(n));
        }
    }
    void commit(bool require_directory_sync = false) {
        if (::fsync(fd_) != 0)
            throw std::runtime_error("file fsync failed");
        auto rc = ::close(fd_);
        fd_ = -1;
        if (rc != 0)
            throw std::runtime_error("file close failed");
        std::filesystem::rename(temporary_, destination_);
        temporary_.clear();
        const auto parent =
            destination_.parent_path().empty() ? std::filesystem::path(".") : destination_.parent_path();
        int directory = ::open(parent.c_str(), O_RDONLY | O_DIRECTORY);
        if (directory >= 0) {
            const auto synced = ::fsync(directory);
            ::close(directory);
            if (require_directory_sync && synced != 0)
                throw std::runtime_error("directory fsync failed");
        }
    }
};
}
