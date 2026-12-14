#include "reply_streams.hpp"
namespace agentluo::chat::detail {
using namespace std::chrono_literals;
void ReplyStreams::receive_stream(const Json& payload, const auth_session::Snapshot& snapshot) {
    std::erase_if(streams_, [](const auto& pair) {
        return Clock::now() - pair.second.touched_at_ > 60s;
    });
    const auto uuid = payload.at("uuid").get<std::string>();
    if (uuid.empty() || uuid.size() > 128)
        throw std::length_error("invalid TTS stream id length");
    const std::string_view uuid_view(uuid);
    if (completed_reply_ids_.contains(uuid_view))
        return;
    if (!streams_.contains(uuid_view) && streams_.size() >= 128)
        throw std::length_error("too many active TTS streams");
    auto iterator = streams_.find(uuid_view);
    if (iterator == streams_.end())
        iterator =
            streams_.try_emplace(std::pmr::string(uuid, &context_.working_memory_), context_.working_memory_).first;
    try {
        auto& stream = iterator->second;
        if (!stream.timestamp_) {
            if (payload.contains("timestamp"))
                stream.timestamp_ = sync_contract::message_time(payload.at("timestamp"));
            if (!stream.timestamp_)
                stream.timestamp_ = wire::now_ms() / 1000.0;
        }
        const int sequence = payload.at("packet_sequence");
        stream.touched_at_ = Clock::now();
        if (stream.seen_.contains(sequence))
            return;
        if (stream.seen_.size() >= 8192)
            throw std::length_error("too many TTS packets");
        stream.seen_.insert(sequence);
        stream.ephemeral_ = stream.ephemeral_ || payload.value("is_ephemeral", false);
        const auto expression = wire::text(payload, "expression");
        if (!expression.empty())
            context_.events_.publish(ExpressionEvent{expression, uuid});
        context_.validate(snapshot);
        const auto text = wire::text(payload, "text");
        if (stream.text_.size() + text.size() > 256 * 1024)
            throw std::length_error("reply buffer limit exceeded");
        stream.text_ += text;
        append_stream_audio(stream, payload);
        const bool final = payload.value("is_final_package", false);
        play_stream(uuid, stream, final, snapshot);
        context_.validate(snapshot);
        if (!text.empty() || final) {
            ChatMessageItem message_item;
            message_item.uuid = uuid;
            message_item.timestamp = stream.timestamp_;
            message_item.role = "assistant";
            message_item.type = "text";
            memory::Reservation event_allocation(context_.working_memory_, stream.text_.size() + 1024);
            message_item.text.assign(stream.text_.data(), stream.text_.size());
            message_item.history_epoch = context_.epoch();
            message_item.data = payload;
            context_.events_.publish(ChatMessageReceivedEvent{std::move(message_item), final});
            context_.validate(snapshot);
        }
        if (final) {
            auto completed = std::move(stream);
            streams_.erase(iterator);
            if (completed_reply_order_.size() >= 2048) {
                completed_reply_ids_.erase(completed_reply_order_.front());
                completed_reply_order_.pop_front();
            }
            completed_reply_ids_.emplace(uuid);
            completed_reply_order_.emplace_back(uuid);
            if (completed.sample_rate_hz_ && !completed.ephemeral_ && !completed.audio_invalid_) {
                auto media = completed.pcm_.take_wav(completed.sample_rate_hz_, completed.channels_);
                context_.sync_for(snapshot, [&] {
                    return context_.sync_->store_media(uuid, "assistant_tts", std::move(media.bytes), ".wav");
                });
            }
        }
    } catch (...) {
        if (auto failed = streams_.find(uuid_view); failed != streams_.end())
            streams_.erase(failed);
        throw;
    }
}
void ReplyStreams::append_stream_audio(AssistantReplyStream& stream, const Json& payload) {
    static const std::string empty_audio;
    const auto audio = payload.find("audio");
    const auto& encoded =
        audio != payload.end() && audio->is_string() ? audio->get_ref<const std::string&>() : empty_audio;
    if (!encoded.empty() && !stream.audio_invalid_) {
        try {
            // 解码与首包 WAV 解析暂时各持有一份 PCM，也须在共享预算内。
            memory::Reservation scratch(context_.working_memory_, encoded.size() * 2 + 1024);
            auto data = wire::unbase64(encoded);
            if (!stream.sample_rate_hz_) {
                auto wav = audio_format::parse(data);
                stream.sample_rate_hz_ = wav.sample_rate;
                stream.channels_ = wav.channels;
                data = std::move(wav.pcm);
            }
            stream.pcm_.append(data);
        } catch (const std::exception& error) {
            stream.audio_invalid_ = true;
            stream.pcm_.clear();
            const bool capacity =
                dynamic_cast<const std::length_error*>(&error) || dynamic_cast<const std::bad_alloc*>(&error);
            context_.alert(capacity ? "CHAT_AUDIO_CAPACITY" : "CHAT_AUDIO_FORMAT", error.what());
        }
    }
}
void ReplyStreams::play_stream(const std::string& uuid,
                               AssistantReplyStream& stream,
                               bool final,
                               const auth_session::Snapshot& snapshot) {
    if (!stream.sample_rate_hz_ || stream.audio_invalid_ || stream.playback_disabled_)
        return;
    const auto pcm = stream.pcm_.pcm();
    const auto available = pcm.size() / (stream.channels_ * 2) * (stream.channels_ * 2);
    if (available == stream.played_bytes_ && !final)
        return;
    auto audio = context_.services_.find<IAudioService>();
    if (!audio) {
        stream.playback_disabled_ = true;
        context_.alert("CHAT_AUDIO_UNAVAILABLE", "audio service unavailable");
        return;
    }
    if (available > stream.played_bytes_)
        context_.events_.publish(LiveAudioPreemptEvent{"chat_ws:" + uuid});
    context_.validate(snapshot);
    try {
        audio->play_pcm_stream_chunk("chat:" + uuid,
                                     pcm.subspan(stream.played_bytes_, available - stream.played_bytes_),
                                     stream.sample_rate_hz_,
                                     stream.channels_,
                                     final);
        stream.played_bytes_ = available;
        return;
    } catch (const std::length_error& error) {
        context_.alert("CHAT_AUDIO_CAPACITY", error.what());
    } catch (const std::bad_alloc& error) {
        context_.alert("CHAT_AUDIO_CAPACITY", error.what());
    } catch (const std::invalid_argument& error) {
        context_.alert("CHAT_AUDIO_FORMAT", error.what());
    } catch (const std::runtime_error& error) {
        context_.alert("CHAT_AUDIO_UNAVAILABLE", error.what());
    }
    stream.playback_disabled_ = true;
    audio->cancel_playback_stream("chat:" + uuid);
}
void ReplyStreams::reset_streams() {
    streams_.clear();
    completed_reply_ids_.clear();
    completed_reply_order_.clear();
    try {
        if (auto audio = context_.services_.find<IAudioService>())
            audio->cancel_playback_stream("chat:");
    } catch (const std::exception& error) {
        context_.alert("CHAT_AUDIO_UNAVAILABLE", error.what());
    }
}

} // namespace agentluo::chat::detail
