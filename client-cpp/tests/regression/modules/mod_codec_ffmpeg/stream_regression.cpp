/**
 * 依赖 FFmpeg、GTest 和模块源码；验证流式解码排空、取消及分配前容量拒绝，需主控注册 Linux 目标。
 */
#ifdef AGENTLUO_DYNAMIC_MODULES
#undef AGENTLUO_DYNAMIC_MODULES
#endif
#define AGENTLUO_DYNAMIC_MODULES 0
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <span>
#include <stdexcept>
#include <string>
#include <vector>
#include "module.cpp"
#include <agentluo/support/private_file.hpp>
#include <gtest/gtest.h>
#include <unistd.h>

namespace {
class StreamingCodec : public ::testing::Test {
  protected:
    std::filesystem::path root;
    void SetUp() override {
        auto pattern = (std::filesystem::temp_directory_path() / "agentluo-codec-stream-XXXXXX").string();
        const auto* made = ::mkdtemp(pattern.data());
        ASSERT_NE(made, nullptr);
        root = made;
    }
    void TearDown() override {
        if (root.parent_path() == std::filesystem::temp_directory_path() &&
            root.filename().string().starts_with("agentluo-codec-stream-"))
            std::filesystem::remove_all(root);
    }
    std::string wav(std::size_t frames = 16000) {
        std::vector<std::byte> pcm(frames * 2);
        for (std::size_t index = 0; index < frames; ++index)
            audio_format::put(pcm, index * 2, static_cast<std::uint16_t>(index % 24000), 2);
        const auto bytes = audio_format::wav(pcm, 16000, 1);
        const auto path = root / "source.wav";
        private_file::write(path, {reinterpret_cast<const char*>(bytes.data()), bytes.size()});
        return path.string();
    }
};
TEST_F(StreamingCodec, BothDecodeEntriesRejectOversizedFilesBeforeOpening) {
    Codec codec;
    auto path = wav();
    std::filesystem::resize_file(path, 64 * 1024 * 1024 + 1);
    EXPECT_THROW(codec.decode_file_to_pcm(path, 0, 0), std::length_error);
    EXPECT_THROW(codec.decode_stream(path, 0, 0, [] { return false; },
                                     [](auto, int, int, double) { FAIL() << "unexpected PCM"; }),
                 std::length_error);
}
TEST_F(StreamingCodec, ConversionAndDrainAreBoundedAndPreserveTail) {
    Codec codec;
    std::size_t total_bytes{}, calls{};
    codec.decode_stream(
        wav(16013),
        48000,
        2,
        [] {
            return false;
        },
        [&](std::span<const std::byte> bytes, int rate, int channels, double) {
            EXPECT_EQ(rate, 48000);
            EXPECT_EQ(channels, 2);
            EXPECT_LE(bytes.size(), 65536u);
            EXPECT_EQ(bytes.size() % 4, 0u);
            total_bytes += bytes.size();
            ++calls;
        });
    EXPECT_NEAR(static_cast<double>(total_bytes), 16013.0 * 3 * 4, 8.0);
    EXPECT_GT(calls, 1u);
}
TEST_F(StreamingCodec, CancellationReachesDecoderAndNextOperationStillWorks) {
    Codec codec;
    bool cancelled{};
    EXPECT_THROW(codec.decode_stream(
                     wav(),
                     48000,
                     1,
                     [&] {
                         return cancelled;
                     },
                     [&](std::span<const std::byte>, int, int, double) {
                         cancelled = true;
                     }),
                 std::runtime_error);
    const auto decoded = codec.decode_file_to_pcm(wav(), 16000, 1);
    EXPECT_EQ(decoded.pcm_s16le.size(), 32000u);
}
TEST_F(StreamingCodec, WholeDecodeAndResampleRejectBeforeLargeOutputAllocation) {
    Codec codec({{"max_decode_bytes", 1024}, {"max_resample_bytes", 1024}});
    EXPECT_THROW(codec.decode_file_to_pcm(wav(), 16000, 1), std::length_error);
    std::vector<std::byte> input(4096);
    EXPECT_THROW(codec.resample_pcm(input, 8000, 1, 192000, 8), std::length_error);
    EXPECT_THROW(Codec(Json{{"max_codec_bytes", 512 * 1024}}), std::invalid_argument);
}
TEST_F(StreamingCodec, DefaultResampleBudgetAllowsExactDrainAndRejectsOneMoreFrame) {
    Codec codec;
    constexpr std::size_t default_budget = 2 * 1024 * 1024;
    std::vector<std::byte> pcm(default_budget / 2);
    EXPECT_EQ(codec.resample_pcm(pcm, 8000, 1, 16000, 1).size(), default_budget);
    pcm.resize(pcm.size() + 2);
    EXPECT_THROW(codec.resample_pcm(pcm, 8000, 1, 16000, 1), std::length_error);
    pcm.resize(8000 * 2);
    EXPECT_THROW(codec.resample_pcm(pcm, 8000, 1, 192000, 8), std::length_error);
}
TEST_F(StreamingCodec, EncoderAcceptsNormalChatDurationWithoutWholeFloatCopy) {
    Codec codec;
    std::vector<std::byte> pcm(16000 * 2 * 30);
    const auto encoded = codec.encode_pcm_to_m4a(pcm, 16000, 1);
    EXPECT_EQ(encoded.duration_ms, 30000);
    EXPECT_FALSE(encoded.bytes.empty());
    EXPECT_LT(encoded.bytes.size(), 1024u * 1024);
    const auto path = root / "encoded.m4a";
    private_file::write(path, {reinterpret_cast<const char*>(encoded.bytes.data()), encoded.bytes.size()});
    std::size_t total{};
    codec.decode_stream(
        path.string(),
        16000,
        1,
        [] {
            return false;
        },
        [&](std::span<const std::byte> bytes, int, int, double) {
            total += bytes.size();
        });
    EXPECT_NEAR(static_cast<double>(total), static_cast<double>(pcm.size()), 4096.0);
}
} // 匿名命名空间
