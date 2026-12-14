/**
 * 依赖 OpenSSL 与存储工具；负责 ALC1 凭据信封的机器密钥派生、加密与验证解密。
 */
#pragma once
#include "capacity.hpp"
#include <agentluo/support/http_client.hpp>
#include <array>
#include <filesystem>
#include <memory>
#include <openssl/evp.h>
#include <openssl/rand.h>
#include <stdexcept>
#include <string>
#include <agentluo/support/storage_utils.hpp>
#include <climits>

namespace agentluo::auth_detail {
inline void crypto_check(int result) {
    if (result <= 0)
        throw std::runtime_error("OpenSSL operation failed");
}
inline std::array<unsigned char, 32> machine_key() {
    std::string machine_id = "agentluo-cpp-fixed-test-salt";
    if (std::filesystem::exists("/etc/machine-id")) {
        auto value = storage::read("/etc/machine-id");
        if (!value.empty())
            machine_id = value;
    }
    return storage::digest("agentluo-cpp/credentials/v1:" + machine_id);
}
inline std::string seal(const std::string& plain) {
    auto key = machine_key();
    std::array<unsigned char, 12> nonce{};
    crypto_check(RAND_bytes(nonce.data(), nonce.size()));
    std::unique_ptr<EVP_CIPHER_CTX, decltype(&EVP_CIPHER_CTX_free)> cipher_context(EVP_CIPHER_CTX_new(),
                                                                                   EVP_CIPHER_CTX_free);
    if (!cipher_context || plain.size() > INT_MAX)
        throw std::runtime_error("invalid credentials size");
    crypto_check(EVP_EncryptInit_ex(cipher_context.get(), EVP_aes_256_gcm(), nullptr, key.data(), nonce.data()));
    std::string envelope = "ALC1";
    envelope.append(reinterpret_cast<char*>(nonce.data()), nonce.size());
    std::string cipher(plain.size() + 16, '\0');
    int written_bytes{}, final_bytes{};
    crypto_check(EVP_EncryptUpdate(cipher_context.get(),
                                   reinterpret_cast<unsigned char*>(cipher.data()),
                                   &written_bytes,
                                   reinterpret_cast<const unsigned char*>(plain.data()),
                                   plain.size()));
    crypto_check(EVP_EncryptFinal_ex(
        cipher_context.get(), reinterpret_cast<unsigned char*>(cipher.data()) + written_bytes, &final_bytes));
    cipher.resize(written_bytes + final_bytes);
    envelope += cipher;
    std::array<unsigned char, 16> tag{};
    crypto_check(EVP_CIPHER_CTX_ctrl(cipher_context.get(), EVP_CTRL_GCM_GET_TAG, tag.size(), tag.data()));
    envelope.append(reinterpret_cast<char*>(tag.data()), tag.size());
    return envelope;
}
inline std::string unseal(const std::string& bytes) {
    if (bytes.size() < 32 || bytes.size() > 1024 * 1024 || bytes.substr(0, 4) != "ALC1")
        throw std::runtime_error("invalid credentials envelope");
    auto key = machine_key();
    std::unique_ptr<EVP_CIPHER_CTX, decltype(&EVP_CIPHER_CTX_free)> cipher_context(EVP_CIPHER_CTX_new(),
                                                                                   EVP_CIPHER_CTX_free);
    if (!cipher_context)
        throw std::bad_alloc();
    crypto_check(EVP_DecryptInit_ex(cipher_context.get(),
                                    EVP_aes_256_gcm(),
                                    nullptr,
                                    key.data(),
                                    reinterpret_cast<const unsigned char*>(bytes.data() + 4)));
    std::string plain(bytes.size(), '\0');
    int written_bytes{}, final_bytes{};
    crypto_check(EVP_DecryptUpdate(cipher_context.get(),
                                   reinterpret_cast<unsigned char*>(plain.data()),
                                   &written_bytes,
                                   reinterpret_cast<const unsigned char*>(bytes.data() + 16),
                                   bytes.size() - 32));
    crypto_check(EVP_CIPHER_CTX_ctrl(
        cipher_context.get(), EVP_CTRL_GCM_SET_TAG, 16, const_cast<char*>(bytes.data() + bytes.size() - 16)));
    crypto_check(EVP_DecryptFinal_ex(
        cipher_context.get(), reinterpret_cast<unsigned char*>(plain.data()) + written_bytes, &final_bytes));
    plain.resize(written_bytes + final_bytes);
    return plain;
}

struct LoginCredential {
    std::string username;
    std::string token;
};

class CredentialStore {
    std::filesystem::path path_;
    bool remember_;

  public:
    explicit CredentialStore(const Json& config)
        : remember_(config.value("auto_login", true) && config.value("remember", true)) {
        if (config.contains("credentials_path")) {
            path_ = config.at("credentials_path").get<std::string>();
        } else {
            const auto directory = config.contains("data_dir")
                ? std::filesystem::path(config.at("data_dir").get<std::string>())
                : storage::home() / ".config/agentluo-cpp";
            path_ = directory / "credentials.enc";
        }
    }

    LoginCredential restore(std::string& server, bool server_configured) const {
        if (!std::filesystem::exists(path_))
            return {};
        const auto saved = Json::parse(unseal(storage::read(path_)));
        capacity::field(saved, "server_url", capacity::kUrlBytes, true);
        const auto saved_server = http::base(saved.at("server_url"));
        if (!server_configured)
            server = saved_server;
        if (!remember_ || !saved.value("auto_login", false) || !saved.value("remember", true)) {
            clear();
            return {};
        }
        capacity::field(saved, "username", capacity::kUsernameBytes, true);
        capacity::field(saved, "login_token", capacity::kTokenBytes, true);
        if (server != saved_server)
            return {};
        return {saved.at("username"), saved.at("login_token")};
    }

    void save(const std::string& server, const LoginCredential& credential) const {
        if (!remember_)
            return;
        const Json saved{{"server_url", server}, {"username", credential.username},
                         {"login_token", credential.token}, {"auto_login", true}};
        storage::atomic_write(path_, seal(saved.dump()));
    }

    void clear() const {
        std::filesystem::remove(path_);
    }
};
} // namespace agentluo::auth_detail
