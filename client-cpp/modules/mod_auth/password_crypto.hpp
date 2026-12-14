#pragma once

#include "credentials.hpp"
#include <memory>
#include <openssl/pem.h>
#include <openssl/rsa.h>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace agentluo::auth_detail {
class PasswordCrypto {
    using Key = std::unique_ptr<EVP_PKEY, decltype(&EVP_PKEY_free)>;
    Key key_{nullptr, EVP_PKEY_free};

  public:
    void invalidate() {
        key_.reset();
    }
    bool has_key() const {
        return static_cast<bool>(key_);
    }
    void load(const Json& document) {
        capacity::field(document, "public_key", 16 * 1024, true);
        const auto& pem = document.at("public_key").get_ref<const std::string&>();
        std::unique_ptr<BIO, decltype(&BIO_free)> key_input(
            BIO_new_mem_buf(pem.data(), static_cast<int>(pem.size())), BIO_free);
        if (!key_input)
            throw std::bad_alloc();
        Key key(
            PEM_read_bio_PUBKEY(key_input.get(), nullptr, nullptr, nullptr), EVP_PKEY_free);
        if (!key)
            throw std::runtime_error("invalid SPKI public key");
        if (EVP_PKEY_get_size(key.get()) > 1024)
            throw std::length_error("authentication RSA ciphertext exceeds 1024 bytes");
        key_ = std::move(key);
    }

    std::string encrypt(const std::string& password) const {
        std::unique_ptr<EVP_PKEY_CTX, decltype(&EVP_PKEY_CTX_free)> cipher_context(EVP_PKEY_CTX_new(key_.get(), nullptr),
                                                                                   EVP_PKEY_CTX_free);
        if (!cipher_context)
            throw std::bad_alloc();
        crypto_check(EVP_PKEY_encrypt_init(cipher_context.get()));
        crypto_check(EVP_PKEY_CTX_set_rsa_padding(cipher_context.get(), RSA_PKCS1_OAEP_PADDING));
        crypto_check(EVP_PKEY_CTX_set_rsa_oaep_md(cipher_context.get(), EVP_sha256()));
        crypto_check(EVP_PKEY_CTX_set_rsa_mgf1_md(cipher_context.get(), EVP_sha256()));
        std::size_t written_bytes{};
        auto* input = reinterpret_cast<const unsigned char*>(password.data());
        crypto_check(EVP_PKEY_encrypt(cipher_context.get(), nullptr, &written_bytes, input, password.size()));
        std::vector<unsigned char> cipher(written_bytes);
        crypto_check(EVP_PKEY_encrypt(cipher_context.get(), cipher.data(), &written_bytes, input, password.size()));
        std::string encoded(4 * ((written_bytes + 2) / 3) + 1, '\0');
        int length = EVP_EncodeBlock(reinterpret_cast<unsigned char*>(encoded.data()), cipher.data(), written_bytes);
        if (length < 0)
            throw std::runtime_error("base64 failed");
        encoded.resize(length);
        return encoded;
    }
};
} // namespace agentluo::auth_detail
