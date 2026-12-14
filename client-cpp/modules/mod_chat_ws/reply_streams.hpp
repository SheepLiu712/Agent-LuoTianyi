#pragma once
#include "chat_context.hpp"

namespace agentluo::chat::detail {
class ReplyStreams {
    ChatContext& context_;
    struct AssistantReplyStream {
        std::pmr::set<int> seen_;
        std::pmr::string text_;
        memory::WavBuffer pcm_;
        std::size_t played_bytes_{};
        int sample_rate_hz_{}, channels_{};
        double timestamp_{};
        bool playback_disabled_{};
        bool ephemeral_{}, audio_invalid_{};
        Clock::time_point touched_at_ = Clock::now();
        explicit AssistantReplyStream(memory::Budget& memory) : seen_(&memory), text_(&memory), pcm_(memory) {
        }
    };
    // 节点、字符串 capacity 和包序号树均从同一预算分配，不再只相加载荷 size。
    std::pmr::map<std::pmr::string, AssistantReplyStream, memory::TextLess> streams_{&context_.working_memory_};
    std::pmr::set<std::pmr::string, memory::TextLess> completed_reply_ids_{&context_.working_memory_};
    std::pmr::deque<std::pmr::string> completed_reply_order_{&context_.working_memory_};
    void append_stream_audio(AssistantReplyStream& stream, const Json& payload);
    void play_stream(const std::string& uuid,
                     AssistantReplyStream& stream,
                     bool final,
                     const auth_session::Snapshot& snapshot);

  public:
    explicit ReplyStreams(ChatContext& context) : context_(context) {
    }
    void receive_stream(const Json&, const auth_session::Snapshot&);
    void reset_streams();
};
} // namespace agentluo::chat::detail
