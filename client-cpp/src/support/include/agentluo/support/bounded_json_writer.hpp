#pragma once
#include <agentluo/contracts/json.hpp>
#include <agentluo/support/atomic_file.hpp>
#include <algorithm>
#include <array>
#include <ostream>
#include <streambuf>

namespace agentluo {
namespace detail {
class JsonFileBuffer final : public std::streambuf {
    AtomicFile& file_;
    std::size_t remaining_;
    std::array<char, 4096> buffer_;

    int sync() override {
        const auto count = static_cast<std::size_t>(pptr() - pbase());
        file_.write({pbase(), count});
        remaining_ -= count;
        reset_buffer();
        return 0;
    }
    int_type overflow(int_type ch) override {
        sync();
        if (traits_type::eq_int_type(ch, traits_type::eof()))
            return traits_type::not_eof(ch);
        if (!remaining_)
            throw std::length_error("JSON output byte limit exceeded");
        return sputc(traits_type::to_char_type(ch));
    }
    void reset_buffer() {
        setp(buffer_.data(), buffer_.data() + std::min(remaining_, buffer_.size()));
    }

  public:
    JsonFileBuffer(AtomicFile& file, std::size_t limit) : file_(file), remaining_(limit) { reset_buffer(); }
};
} // namespace detail

inline void write_bounded_json(const std::filesystem::path& path, const Json& value, std::size_t limit) {
    AtomicFile file(path);
    detail::JsonFileBuffer buffer(file, limit);
    std::ostream stream(&buffer);
    stream.exceptions(std::ios::badbit | std::ios::failbit);
    stream << value << std::flush;
    file.commit();
}
} // namespace agentluo
