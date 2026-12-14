#pragma once

#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <stdexcept>
#include <string>
#include <system_error>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

namespace agentluo::local_ipc_detail {
class UnixListener {
    int directory_fd_{-1};
    int lock_fd_{-1};
    int socket_fd_{-1};
    int socket_path_fd_{-1};
    std::string parent_, name_, lock_name_;
    struct stat directory_status_{}, lock_status_{}, socket_status_{};
    bool bound_{};

    static void verify_directory(const std::filesystem::path& path) {
        struct stat status{};
        if (::lstat(path.c_str(), &status) < 0 || !S_ISDIR(status.st_mode) ||
            (status.st_uid != 0 && status.st_uid != ::geteuid()) ||
            ((status.st_mode & 0022) && !(status.st_mode & S_ISVTX)))
            throw std::runtime_error("IPC runtime directory or ancestor is unsafe");
        if (path != path.root_path())
            verify_directory(path.parent_path());
    }

    static std::filesystem::path prepare_directory(const std::filesystem::path& path) {
        std::error_code error;
        auto resolved = std::filesystem::canonical(path, error);
        if (!error) {
            verify_directory(resolved);
            return resolved;
        }
        if (error != std::errc::no_such_file_or_directory || path == path.root_path())
            throw std::runtime_error("IPC runtime directory resolution failed");
        const auto parent = prepare_directory(path.parent_path());
        const auto target = parent / path.filename();
        const auto created = ::mkdir(target.c_str(), 0700);
        if (created < 0 && errno != EEXIST)
            throw std::runtime_error("IPC runtime directory creation failed");
        // 只通过打开的目录描述符修改新目录，不能跟随替换进来的符号链接。
        const int directory = ::open(target.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
        if (directory < 0)
            throw std::runtime_error("IPC runtime directory open failed");
        const auto permissions = created == 0 ? ::fchmod(directory, 0700) : 0;
        ::close(directory);
        if (permissions < 0)
            throw std::runtime_error("IPC runtime directory permissions failed");
        verify_directory(target);
        return target;
    }

    static bool kernel_socket_exists(const std::string& path) {
        // 活着但尚未 listen 的旧实例也返回 ECONNREFUSED，必须额外查内核活动表。
        std::ifstream sockets("/proc/net/unix");
        if (!sockets)
            throw std::runtime_error("IPC cannot verify active Unix sockets");
        std::string line;
        struct stat expected{};
        if (::lstat(path.c_str(), &expected) < 0)
            throw std::runtime_error("IPC existing socket disappeared during verification");
        std::getline(sockets, line);
        while (std::getline(sockets, line)) {
            std::istringstream row(line);
            std::string field;
            for (int column = 0; column < 7; ++column)
                if (!(row >> field))
                    throw std::runtime_error("IPC invalid active Unix socket table");
            std::string name;
            std::getline(row, name);
            if (!name.empty())
                name.erase(0, 1);
            // 旧实例可能以相对路径 bind；无法还原其 cwd 时，对同名相对路径保守拒绝。
            if (name == path || (!name.empty() && name[0] != '@' && std::filesystem::path(name).is_relative() &&
                                 std::filesystem::path(name).filename() == std::filesystem::path(path).filename()))
                return true;
            struct stat alias{};
            if (!name.empty() && name[0] == '/' && ::stat(name.c_str(), &alias) == 0 &&
                alias.st_dev == expected.st_dev && alias.st_ino == expected.st_ino)
                return true;
        }
        if (sockets.bad())
            throw std::runtime_error("IPC active Unix socket table read failed");
        return false;
    }

    static bool same_inode(const struct stat& left, const struct stat& right) {
        return left.st_dev == right.st_dev && left.st_ino == right.st_ino;
    }

    bool unchanged_directory() const {
        struct stat current{};
        return ::lstat(parent_.c_str(), &current) == 0 && S_ISDIR(current.st_mode) &&
               same_inode(current, directory_status_);
    }

    bool unchanged_lock() const {
        struct stat current{};
        return ::fstatat(directory_fd_, lock_name_.c_str(), &current, AT_SYMLINK_NOFOLLOW) == 0 &&
               S_ISREG(current.st_mode) && same_inode(current, lock_status_);
    }

    void recover_stale(const sockaddr_un& address, const std::string& path) {
        struct stat before{};
        if (::fstatat(directory_fd_, name_.c_str(), &before, AT_SYMLINK_NOFOLLOW) < 0) {
            if (errno == ENOENT)
                return;
            throw std::runtime_error("IPC socket stat failed");
        }
        if (!S_ISSOCK(before.st_mode) || before.st_uid != ::geteuid())
            throw std::runtime_error("IPC existing path is not an owned socket");
        if (kernel_socket_exists(path))
            throw std::runtime_error("IPC socket belongs to a live process");
        const int probe = ::socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
        if (probe < 0)
            throw std::runtime_error("IPC probe socket failed");
        const auto connected = ::connect(probe, reinterpret_cast<const sockaddr*>(&address), sizeof(address));
        const auto error = errno;
        ::close(probe);
        // 仅连接被明确拒绝时视为失活；队列满、权限错误和连接进行中都拒绝接管。
        if (connected == 0 || error != ECONNREFUSED || kernel_socket_exists(path))
            throw std::runtime_error("IPC socket is active or cannot be verified stale");
        struct stat after{};
        if (!unchanged_directory() || !unchanged_lock() ||
            ::fstatat(directory_fd_, name_.c_str(), &after, AT_SYMLINK_NOFOLLOW) < 0 || !S_ISSOCK(after.st_mode) ||
            !same_inode(before, after))
            throw std::runtime_error("IPC path changed during recovery");
        if (::unlinkat(directory_fd_, name_.c_str(), 0) < 0)
            throw std::runtime_error("IPC stale socket removal failed");
    }

  public:
    UnixListener() = default;
    UnixListener(const UnixListener&) = delete;
    UnixListener& operator=(const UnixListener&) = delete;
    ~UnixListener() {
        close();
    }

    int fd() const {
        return socket_fd_;
    }

    void close() noexcept {
        if (socket_fd_ >= 0)
            ::close(socket_fd_);
        socket_fd_ = -1;
        struct stat current{};
        if (bound_ && unchanged_directory() && unchanged_lock() &&
            ::fstatat(directory_fd_, name_.c_str(), &current, AT_SYMLINK_NOFOLLOW) == 0 && S_ISSOCK(current.st_mode) &&
            same_inode(current, socket_status_))
            ::unlinkat(directory_fd_, name_.c_str(), 0);
        bound_ = false;
        // 保留 O_PATH 到删除检查之后，避免 socket inode 在关闭监听 fd 后被重用。
        if (socket_path_fd_ >= 0)
            ::close(socket_path_fd_);
        socket_path_fd_ = -1;
        // 锁文件不能删除，否则等待者和新启动者可能锁住不同 inode。
        if (lock_fd_ >= 0)
            ::close(lock_fd_);
        lock_fd_ = -1;
        if (directory_fd_ >= 0)
            ::close(directory_fd_);
        directory_fd_ = -1;
    }

    void bind(const std::string& path, int backlog) {
        close();
        sockaddr_un address{};
        address.sun_family = AF_UNIX;
        if (path.empty() || path.size() >= sizeof(address.sun_path) || path.find('\0') != std::string::npos)
            throw std::invalid_argument("invalid IPC socket_path");
        const auto original = std::filesystem::absolute(path);
        name_ = original.filename().string();
        if (name_.empty() || name_ == "." || name_ == "..")
            throw std::invalid_argument("invalid IPC socket filename");
        parent_ = prepare_directory(original.parent_path()).string();
        const auto full = (std::filesystem::path(parent_) / name_).string();
        if (full.size() >= sizeof(address.sun_path))
            throw std::invalid_argument("resolved IPC socket_path too long");
        std::memcpy(address.sun_path, full.c_str(), full.size() + 1);
        lock_name_ = name_ + ".lock";
        try {
            directory_fd_ = ::open(parent_.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
            if (directory_fd_ < 0 || ::fstat(directory_fd_, &directory_status_) < 0 || !unchanged_directory())
                throw std::runtime_error("IPC runtime directory is unsafe");
            lock_fd_ = ::openat(
                directory_fd_, lock_name_.c_str(), O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0600);
            if (lock_fd_ < 0 || ::fstat(lock_fd_, &lock_status_) < 0 || !S_ISREG(lock_status_.st_mode) ||
                lock_status_.st_uid != ::geteuid() || lock_status_.st_nlink != 1 || (lock_status_.st_mode & 0077) ||
                ::flock(lock_fd_, LOCK_EX | LOCK_NB) < 0 || !unchanged_lock() || ::fchmod(lock_fd_, 0600) < 0)
                throw std::runtime_error("IPC socket path is locked or lock file is unsafe");
            recover_stale(address, full);
            if (!unchanged_directory() || !unchanged_lock())
                throw std::runtime_error("IPC path changed before bind");
            socket_fd_ = ::socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
            if (socket_fd_ < 0 || ::bind(socket_fd_, reinterpret_cast<sockaddr*>(&address), sizeof(address)) < 0)
                throw std::runtime_error("IPC bind failed: " + std::string(std::strerror(errno)));
            socket_path_fd_ = ::openat(directory_fd_, name_.c_str(), O_PATH | O_NOFOLLOW | O_CLOEXEC);
            const auto inspected = socket_path_fd_ < 0 ? -1 : ::fstat(socket_path_fd_, &socket_status_);
            if (inspected < 0 || !S_ISSOCK(socket_status_.st_mode) || socket_status_.st_uid != ::geteuid()) {
                throw std::runtime_error("IPC socket path changed after bind");
            }
            bound_ = true;
            // O_PATH 固定文件 inode，借 proc 描述符路径 chmod，避免跟随 socket 路径上的新符号链接。
            const auto descriptor_path = "/proc/self/fd/" + std::to_string(socket_path_fd_);
            const auto permissions = ::chmod(descriptor_path.c_str(), 0600);
            struct stat current{};
            if (permissions < 0 || !unchanged_directory() || !unchanged_lock() ||
                ::fstatat(directory_fd_, name_.c_str(), &current, AT_SYMLINK_NOFOLLOW) < 0 ||
                !same_inode(current, socket_status_) || ::listen(socket_fd_, backlog) < 0)
                throw std::runtime_error("IPC chmod/listen failed");
        } catch (...) {
            close();
            throw;
        }
    }
};
} // namespace agentluo::local_ipc_detail
