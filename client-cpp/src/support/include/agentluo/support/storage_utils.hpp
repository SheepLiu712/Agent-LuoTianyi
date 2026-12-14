/**
 * 依赖 OpenSSL EVP 与 POSIX 文件接口，提供 SHA-256 标识和权限受限的原子存储工具。
 */
#pragma once
#include <cstddef>
#include <array>
#include <agentluo/support/atomic_file.hpp>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iterator>
#include <memory>
#include <openssl/evp.h>
#include <openssl/rand.h>
#include <sstream>
#include <stdexcept>
#include <string>
#include <string_view>

namespace agentluo::storage {
inline std::filesystem::path home() {
    const char* value = std::getenv("HOME");
    if (!value || !*value)
        throw std::runtime_error("HOME is not set; configure data_dir");
    return value;
}
inline std::array<unsigned char, 32> digest(std::string_view value) {
    std::array<unsigned char, 32> result{};
    unsigned int length{};
    if (EVP_Digest(value.data(), value.size(), result.data(), &length, EVP_sha256(), nullptr) != 1 ||
        length != result.size())
        throw std::runtime_error("SHA256 failed");
    return result;
}
inline std::string hash(std::string_view value) {
    std::ostringstream out;
    for (auto c : digest(value))
        out << std::hex << std::setw(2) << std::setfill('0') << static_cast<unsigned>(c);
    return out.str();
}
inline std::string read(const std::filesystem::path& file) {
    std::ifstream stream(file, std::ios::binary);
    if (!stream)
        throw std::runtime_error("cannot read " + file.string());
    return {std::istreambuf_iterator<char>(stream), std::istreambuf_iterator<char>()};
}
inline void atomic_write(const std::filesystem::path& path, std::string_view bytes) {
    AtomicFile output(path);
    output.write(bytes);
    output.commit();
}
}
