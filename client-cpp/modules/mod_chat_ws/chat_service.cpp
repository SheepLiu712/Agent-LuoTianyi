#include "chat_service.hpp"
#include "voice_upload.hpp"

namespace agentluo::chat::detail {
ChatService::ChatService(ServiceRegistry& services, EventBus& events, const Json& config)
    : context_(services, events, config), deliveries_(context_, config), inbound_(context_, deliveries_),
      connection_(context_, deliveries_, inbound_, config) {
}
ChatService::~ChatService() {
    stop();
}
void ChatService::stop() {
    if (!connection_.stop())
        return;
    deliveries_.stop();
    inbound_.stop();
}
void ChatService::start(bool auto_connect) {
    if (auto_connect)
        connect();
}
void ChatService::connect() {
    connection_.connect();
}
void ChatService::disconnect() {
    connection_.disconnect();
}
bool ChatService::chat_ready() const {
    return context_.chat_ready();
}
void ChatService::send_llm_response(const Json& payload) {
    inbound_.send_llm_response(payload);
}
std::future<Json> ChatService::prepare_call_switch(std::string character) {
    return connection_.prepare_call_switch(std::move(character));
}
void ChatService::transient(std::string type, Json payload) {
    try {
        if (chat_ready())
            context_.send_for(wire::frame(std::move(type), std::move(payload)),
                              auth_session::capture(*context_.auth_, context_.session_));
    } catch (const std::exception&) { /* 临时消息仅尽力发送。 */
    }
}
std::future<Json> ChatService::send_text(std::string text, std::string id, bool proactive) {
    if (wire::characters(text) > 20000)
        throw std::length_error("text exceeds 20000 characters");
    return deliveries_.enqueue("user_text", {{"text", std::move(text)}, {"is_proactive", proactive}}, std::move(id));
}
constexpr std::size_t kImageBytes = 6 * 1024 * 1024;
static void require_image_mime(const std::string& mime) {
    if (!mime.starts_with("image/") || mime.size() == 6)
        throw std::invalid_argument("invalid image MIME");
}
std::future<Json> ChatService::send_image(std::vector<std::byte> bytes, std::string mime) {
    if (bytes.empty() || bytes.size() > kImageBytes)
        throw std::length_error("image must be 1..6 MiB");
    require_image_mime(mime);
    return deliveries_.enqueue("user_image", {{"image_base64", wire::base64(bytes)}, {"mime_type", mime}});
}
std::future<Json> ChatService::send_image(Json payload, std::string id) {
    require_image_mime(wire::text(payload, "mime_type"));
    wire::validate_base64(payload.at("image_base64"), kImageBytes);
    return deliveries_.enqueue("user_image", std::move(payload), std::move(id));
}
void ChatService::send_touch(std::string area) {
    transient("user_touch", {{"touch_area", area}});
}
void ChatService::send_typing(std::size_t length) {
    {
        std::lock_guard lock(context_.mutex_);
        if (Clock::now() - typing_at_ < 250ms)
            return;
        typing_at_ = Clock::now();
    }
    transient("user_typing", {{"text_length", length}});
}
std::future<Json> ChatService::send_voice(Json payload, std::string id) {
    VoiceUpload::validate_phase(payload);
    return deliveries_.enqueue("user_voice", std::move(payload), std::move(id));
}
std::future<Json> ChatService::send_voice_pcm(std::vector<std::byte> pcm, int sample_rate_hz) {
    const auto snapshot = auth_session::capture(*context_.auth_, context_.session_);
    audio_format::validate(sample_rate_hz, 1, pcm.size());
    const auto duration_ms = static_cast<std::int64_t>(pcm.size() / 2) * 1000 / sample_rate_hz;
    if (duration_ms < 500 || duration_ms > 30500)
        throw std::length_error("voice duration must be 500..30500 ms");
    const auto id = wire::id();
    const auto retained_bytes = pcm.size();
    return deliveries_.submit_tracked_delivery(
        deliveries_.outgoing_message(id, "voice"),
        VoiceUpload{context_, deliveries_, snapshot, std::move(pcm), sample_rate_hz, id},
        snapshot,
        retained_bytes);
}
} // namespace agentluo::chat::detail
