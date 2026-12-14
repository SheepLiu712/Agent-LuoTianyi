#include "call_session.hpp"
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/kernel/pinned_task_executor.hpp>

namespace agentluo::call::detail {
using namespace std::chrono_literals;

static std::shared_ptr<IAudioService> require_audio(ServiceRegistry& services) {
    auto audio = services.find<IAudioService>();
    if (!audio)
        throw std::runtime_error("call requires audio service");
    return audio;
}
CallSession::CallSession(ServiceRegistry& services, EventBus& events, const Json& config)
    : services_(services), events_(events), auth_(services.find<IAuthService>()),
      session_(auth_session::find(services)), audio_(require_audio(services)), transport_(mailbox_, session_, config),
      uplink_(transport_), capture_(std::make_shared<CaptureIngress>(mailbox_, audio_)), playback_(*audio_),
      timeout_ms_(std::clamp(config.value("timeout_ms", 10000), 100, 30000)),
      hangup_timeout_ms_(std::clamp(config.value("hangup_timeout_ms", 2000), 100, 10000)) {
    if (!auth_)
        throw std::runtime_error("call requires auth service");
}
void CallSession::alert(const std::string& message) noexcept {
    try {
        events_.publish(SystemAlertEvent{"error", "CALL_PROTOCOL", message});
    } catch (...) {
    }
}
// Same-state publications carry local mute and barge-in changes.
static bool allows_transition(CallState::Status from, CallState::Status to) {
    using enum CallState::Status;
    switch (from) {
    case Idle:
    case Ended:
        return to == Preparing;
    case Preparing:
        return to == Preparing || to == Ringing || to == Active || to == Reconnecting || to == Ended;
    case Ringing:
        return to == Ringing || to == Active || to == Reconnecting || to == Ended;
    case Active:
    case Reconnecting:
        return to == Active || to == Reconnecting || to == Ended;
    }
    return false;
}
void CallSession::publish(CallState::Status status,
                          std::string name,
                          const Json& data,
                          std::string reason,
                          std::optional<std::uint32_t> final_cursor) {
    CallState copy;
    {
        std::unique_lock session_lock(session_->mutex);
        if (status != CallState::Idle && status != CallState::Ended) {
            if (!call_identity_)
                throw std::runtime_error("call has no authenticated identity");
            auth_session::require(*auth_, *session_, *call_identity_);
        }
        std::lock_guard lock(state_mutex_);
        if (!allows_transition(state_.status, status))
            return;
        state_.status = status;
        state_.state = std::move(name);
        state_.reason = std::move(reason);
        state_.data = data;
        state_.seq = final_cursor.value_or(downlink_.cursor());
        state_.data["muted"] = capture_->muted();
        state_.call_id = call_id_;
        copy = state_;
    }
    events_.publish(CallStateEvent{std::move(copy)});
}

void CallSession::clear_session() {
    switch_cancel_.request_stop();
    {
        std::lock_guard lock(session_->mutex);
        bound_ = false;
        bound_generation_ = 0;
        call_identity_.reset();
    }
    mailbox_.begin_connection(++connection_);
    deadline_ = reconnect_at_ = {};
    resume_ = authenticated_ = authentication_sent_ = ending_ = switching_ = false;
    resumed_state_ = nullptr;
    reconnect_attempts_ = 0;
    uplink_.reset();
    playback_.reset();
    try {
        capture_->stop_capture();
    } catch (const std::exception& error) {
        alert(error.what());
    }
    try {
        audio_->cancel_playback_stream("call:");
    } catch (const std::exception& error) {
        alert(error.what());
    }
    mailbox_.clear_completions();
}
void CallSession::terminate_session(const std::string& reason, const Json& value) {
    if (!bound_)
        return;
    clear_session();
    try {
        transport_.close(reason == "authentication_changed");
    } catch (const std::exception& error) {
        alert(error.what());
    }
    // Retain the public terminal id and cursor, release the packet cache before publication.
    const auto cursor = downlink_.cursor();
    downlink_.reset();
    publish(CallState::Ended, "ended", value, reason, cursor);
    call_id_.clear();
}
void CallSession::end_identity() {
    terminate_session("authentication_changed");
}
void CallSession::send(const Json& value) {
    auto lock = lock_and_require_identity();
    transport_.send_wire(value.dump());
}
void CallSession::send_sequenced_control(Json value) {
    auto lock = lock_and_require_identity();
    uplink_.send_sequenced_control(std::move(value), call_id_);
}
void CallSession::ack() {
    auto lock = lock_and_require_identity();
    uplink_.ack(call_id_, downlink_.cursor());
}
void CallSession::start_uplink_capture() {
    auto lock = lock_and_require_identity();
    if (!stopped_ && !resume_ && !ending_)
        capture_->start_uplink_capture(connection_, call_identity_->generation);
}
void CallSession::drain_capture() {
    for (unsigned batch = 0; batch < 8 && !stopped_; ++batch) {
        auto lock = lock_and_require_identity();
        auto pcm = capture_->take(connection_, call_identity_->generation);
        if (!pcm)
            return;
        try {
            uplink_.send_pcm(std::move(*pcm));
        } catch (const SocketSendError&) {
            throw;
        } catch (...) {
            mailbox_.uplink_error(connection_);
            return;
        }
    }
    mailbox_.capture_ready(connection_);
}
void CallSession::confirm_rendered_stream(std::uint32_t stream) {
    if (!authenticated_ || resume_ || ending_)
        return;
    auto confirmation = playback_.confirmation(stream);
    if (!confirmation)
        return;
    // A transport failure after retention will replay this sequence on resume.
    try {
        send_sequenced_control(std::move(*confirmation));
    } catch (const SocketSendError&) {
        playback_.confirmed(stream);
        throw;
    }
    playback_.confirmed(stream);
}
void CallSession::apply_contiguous_packet(const InboundPacket& packet) {
    if (const auto* frame = std::get_if<CallAudioFrame>(&packet)) {
        if (ending_ || !playback_.accept(*frame))
            return;
        events_.publish(LiveAudioPreemptEvent{"call"});
        auto lock = lock_and_require_identity();
        playback_.play(*frame);
        return;
    }
    const auto& value = std::get<Json>(packet);
    const auto type = value.at("type").get<std::string>();
    if (type == "call.state") {
        if (ending_)
            return;
        const auto state_name = value.at("state").get<std::string>();
        if (state_name == "preparing")
            publish(CallState::Preparing, state_name, value);
        else if (state_name == "ringing")
            publish(CallState::Ringing, state_name, value);
    } else if (type == "call.active") {
        if (ending_)
            return;
        ack();
        // 恢复时重放的 active 帧不能越过发送排空屏障重新开启麦克风。
        if (resume_)
            return;
        deadline_ = {};
        start_uplink_capture();
        publish(CallState::Active, "active", value);
    } else if (type == "audio.stream_started") {
        if (ending_)
            return;
        playback_.register_stream(value);
    } else if (type == "call.ended") {
        try {
            ack();
        } catch (const SocketSendError&) {
        }
        terminate_session(value.value("end_reason", "ended"), value);
    } else if (type == "error")
        throw ProtocolError(400, value);
}
void CallSession::receive_ordered(std::uint32_t sequence, InboundPacket packet) {
    if (downlink_.duplicate(sequence)) {
        ack();
        return;
    }
    if (const auto* value = std::get_if<Json>(&packet);
        value && value->value("type", "") == "playback.stop" && downlink_.process_stop(*value)) {
        playback_.interrupt(number(value->at("stream_id")));
        send_sequenced_control(
            {{"type", "playback.stopped"}, {"response_id", value->at("response_id")}, {"stop_seq", sequence}});
    }
    downlink_.enqueue(sequence, std::move(packet));
    while (auto next = downlink_.take_contiguous()) {
        apply_contiguous_packet(*next);
        if (!bound_)
            return;
    }
    {
        std::lock_guard lock(state_mutex_);
        state_.seq = downlink_.cursor();
        state_.call_id = call_id_;
    }
    ack();
    if (downlink_.has_gap())
        send({{"protocol", "call.v1"},
              {"type", "nack"},
              {"call_id", call_id_},
              {"missing_seq", downlink_.cursor() + 1}});
}
bool CallSession::receive_handshake(const std::string& type) {
    auto session_lock = lock_and_require_identity();
    if (type == "system_ready") {
        if (authentication_sent_)
            return true;
        authentication_sent_ = true;
        const auto tokens = auth_->tokens(); // guard binds any refreshed token to this call.
        send(authentication(*tokens));
        return true;
    }
    if (type == "auth_ok") {
        if (authenticated_)
            return true;
        if (!authentication_sent_)
            throw std::invalid_argument("call auth_ok before user_auth");
        authenticated_ = true;
        if (resume_) {

            transport_.send_wire(Json{
                {"protocol", "call.v1"},
                {"type", "call.resume"},
                {"call_id", call_id_},
                {"character_id", character_},
                {"last_contiguous_server_seq",
                 downlink_.cursor()}}.dump());
        } else
            send_sequenced_control({{"type", "call.start"},
                                    {"character_id", character_},
                                    {"client_request_id", "call-" + std::to_string(connection_)},
                                    {"audio", {{"encoding", "pcm_s16le"}, {"sample_rate", 16000}, {"channels", 1}}}});
        return true;
    }
    if (type == "auth_error")
        throw std::runtime_error("call authentication rejected");
    return false;
}
void CallSession::receive_resumed(Json value) {
    if (ending_)
        return;
    if (!resume_)
        throw std::invalid_argument("unexpected call.resumed");
    if (value.at("character_id") != character_ ||
        number(value.at("last_contiguous_server_seq"), true) != downlink_.cursor())
        throw std::invalid_argument("resume context mismatch");
    uplink_.begin_replay(number(value.at("last_contiguous_client_seq"), true));
    resumed_state_ = std::move(value);
    pump_replay();
}
void CallSession::pump_replay() {
    {
        auto lock = lock_and_require_identity();
        if (!uplink_.pump_replay())
            return;
    }
    resume_ = false;
    deadline_ = {};
    reconnect_at_ = {};
    reconnect_attempts_ = 0;
    ack();
    for (auto stream : playback_.rendered_streams())
        confirm_rendered_stream(stream);
    start_uplink_capture();
    publish(CallState::Active, "active", resumed_state_);
    resumed_state_ = nullptr;
}
void CallSession::receive(std::string wire, bool binary) {
    if (state().status == CallState::Ended)
        return;
    {
        auto session_lock = lock_and_require_identity();
    }
    if (binary) {
        auto audio_frame = CallAudioFrameCodec::decode(std::as_bytes(std::span(wire.data(), wire.size())));
        if (!authenticated_ || audio_frame.route != 2 || !audio_frame.stream_id)
            throw std::invalid_argument("invalid call downlink route/direction");
        const auto sequence = audio_frame.seq;
        receive_ordered(sequence, std::move(audio_frame));
        return;
    }
    auto value = Json::parse(wire);
    const auto type = value.value("type", std::string{});
    if (receive_handshake(type))
        return;
    if (!authenticated_)
        throw std::invalid_argument("call frame before authentication");
    if (value.value("protocol", std::string{}) != "call.v1")
        throw std::invalid_argument("invalid call protocol");
    if (type == "error")
        throw ProtocolError(400, value);
    const auto id = value.value("call_id", std::string{});
    if (id.empty())
        throw std::invalid_argument("missing call id");
    {

        if (call_id_.empty())
            call_id_ = id;
        else if (id != call_id_)
            throw std::invalid_argument("call id mismatch");
    }
    if (type == "ack") {
        uplink_.acknowledge(number(value.at("ack_seq"), true));
        return;
    }
    if (type == "nack") {
        auto lock = lock_and_require_identity();
        uplink_.resend(number(value.at("missing_seq")));
        return;
    }
    if (type == "call.resumed") {
        receive_resumed(std::move(value));
        return;
    }
    const auto sequence = number(value.at("seq"));
    receive_ordered(sequence, std::move(value));
}
void CallSession::reconnect(bool overflow) {
    if (identity_changed()) {
        end_identity();
        return;
    }
    if (reconnect_at_ != Clock::time_point{} || stopped_ || state().status == CallState::Ended)
        return;
    {
        auto session_lock = lock_and_require_identity();
    }
    authenticated_ = false;
    uplink_.begin_connection(true);
    resumed_state_ = nullptr;
    capture_->stop_capture();
    // 本地异常关闭丢弃旧连接未发送副本；恢复仅以服务端确认游标决定回放。
    transport_.close(true);

    deadline_ = {};
    if (ending_ || state().call_id.empty()) {
        terminate_session(overflow ? "backpressure" : "disconnected");
        return;
    }
    if (reconnect_attempts_ >= 5) {
        terminate_session("recovery_timeout");
        return;
    }
    resume_ = true;
    reconnect_at_ = Clock::now() + std::chrono::milliseconds(200u << reconnect_attempts_);
    publish(CallState::Reconnecting, "reconnecting", Json::object(), overflow ? "backpressure" : "disconnected");
}
void CallSession::timer_tick() {
    if (!bound_)
        return;
    const auto now = Clock::now();
    if (switching_) {
        if (now >= deadline_)
            terminate_session("switch_timeout");
        return;
    }
    if (uplink_.replaying())
        pump_replay();
    if (authenticated_ && !resume_) {
        auto lock = lock_and_require_identity();
        uplink_.pump_uplink();
        if (uplink_.ack_pending())
            ack();
    }
    if (reconnect_at_ != Clock::time_point{} && now >= reconnect_at_) {
        reconnect_at_ = {};
        ++reconnect_attempts_;
        open(true);
    } else if (deadline_ != Clock::time_point{} && now >= deadline_) {
        if (resume_ && !ending_)
            reconnect();
        else
            terminate_session(ending_ ? "hangup_timeout" : "handshake_timeout");
    }
}
void CallSession::open(bool resume) {
    mailbox_.begin_connection(++connection_);
    transport_.stop();
    auto lock = lock_and_require_identity();
    if (stopped_)
        return;
    uplink_.begin_connection(resume);
    authentication_sent_ = authenticated_ = false;
    resumed_state_ = nullptr;
    resume_ = resume;
    deadline_ = Clock::now() + std::chrono::milliseconds(timeout_ms_);
    transport_.start(connection_, *call_identity_);
}
void CallSession::local_control(Mailbox::Action action, bool value) {
    auto current = state();
    bool mute = action == Mailbox::Action::Mute;
    if (mute)
        capture_->mute(value);
    else {
        if (current.status != CallState::Active)
            return;
        playback_.barge_in();
    }
    auto data = current.data;
    data["local_control"] = mute ? "mute" : "barge_in";
    publish(current.status, current.state, data, current.reason);
}
void CallSession::begin_call(std::string character,
                             const auth_session::Snapshot& snapshot,
                             Clock::time_point queued_at) {
    if (bound_) {
        alert("call already in progress");
        return;
    }
    {
        std::lock_guard lock(session_->mutex);
        auth_session::require(*auth_, *session_, snapshot);
        revoked_ = false;
        call_identity_ = snapshot;
        bound_generation_ = snapshot.generation;
        bound_ = true;
    }
    capture_->mute(false);
    character_ = std::move(character);
    call_id_.clear();
    mailbox_.clear_completions();
    mailbox_.begin_connection(++connection_);
    switching_ = true;
    switch_cancel_ = std::stop_source{};
    deadline_ = queued_at + std::chrono::milliseconds(timeout_ms_);
    publish(CallState::Preparing, "preparing");
    if (stopped_)
        return;
    if (Clock::now() >= deadline_) {
        terminate_session("switch_timeout");
        return;
    }
    auto chat = services_.find<IChatService>();
    if (!chat) {
        mailbox_.switch_result(connection_, true);
        return;
    }
    // A provider may block on entry or return an async future that joins on destruction.
    // The kernel pins the task and provider independently of the session's shutdown.
    auto prepare = [weak = weak_from_this(), chat = std::move(chat), auth = auth_, identity = session_,
                    snapshot, character = character_, generation = connection_, deadline = deadline_,
                    cancelled = switch_cancel_.get_token()] {
        auto current = [&] {
            return !cancelled.stop_requested() && Clock::now() < deadline &&
                   identity->generation == snapshot.generation;
        };
        bool ready = false;
        try {
            if (!current())
                return;
            if (chat->chat_ready()) {
                if (!current())
                    return;
                auth_session::require(*auth, *identity, snapshot);
                auto result = chat->prepare_call_switch(character);
                while (current() && result.wait_until(std::min(deadline, Clock::now() + 10ms)) ==
                                        std::future_status::timeout) {
                }
                if (!current())
                    return;
                result.get();
            }
            ready = true;
        } catch (...) {
            ready = false;
        }
        if (auto session = weak.lock(); session && current() && !session->stopped_)
            session->mailbox_.switch_result(generation, ready);
    };
    if (!start_pinned_task(std::move(prepare)))
        mailbox_.switch_result(connection_, false);
}
void CallSession::request_resume(const std::string& id) {
    if (!bound_ || ending_ || call_id_.empty() || id != call_id_) {
        alert("resume requires the current call id");
        return;
    }
    {
        auto lock = lock_and_require_identity();
    }
    capture_->stop_capture();
    ending_ = false;
    reconnect_at_ = {};
    if (reconnect_attempts_ >= 5) {
        terminate_session("recovery_timeout");
        return;
    }
    ++reconnect_attempts_;
    publish(CallState::Reconnecting, "reconnecting");
    open(true);
}
void CallSession::request_hangup(const std::string& reason) {
    if (state().status == CallState::Ended || state().status == CallState::Idle || ending_)
        return;
    {
        auto session_lock = lock_and_require_identity();
    }
    ending_ = true;
    reconnect_at_ = {};
    if (!authenticated_ || resume_) {
        terminate_session(reason);
        return;
    }
    capture_->stop_capture();
    playback_.barge_in();
    send_sequenced_control({{"type", "call.hangup"}, {"reason", reason}});
    deadline_ = Clock::now() + std::chrono::milliseconds(hangup_timeout_ms_);
}
void CallSession::dispatch(Mailbox::Work work) {
    using Kind = Mailbox::Kind;
    using Action = Mailbox::Action;
    if (bound_ && identity_changed())
        end_identity();
    switch (work.kind) {
    case Kind::SwitchReady:
    case Kind::SwitchFailed:
        if (!switching_ || work.generation != connection_ || !bound_)
            break;
        switching_ = false;
        switch_cancel_.request_stop();
        if (Clock::now() >= deadline_)
            terminate_session("switch_timeout");
        else if (work.kind == Kind::SwitchFailed)
            terminate_session("switch_failed");
        else
            open(false);
        break;
    case Kind::Completion:
        if (!bound_)
            break;
        switch (work.outcome) {
        case AudioPlaybackOutcome::Completed:
            playback_.rendered(work.stream);
            confirm_rendered_stream(work.stream);
            break;
        case AudioPlaybackOutcome::Cancelled:
            playback_.abandon(work.stream);
            break;
        case AudioPlaybackOutcome::Failed:
            if (playback_.abandon(work.stream))
                alert("call playback failed");
            break;
        }
        break;
    case Kind::Network:
        if (work.generation == connection_ && reconnect_at_ == Clock::time_point{})
            receive(std::move(work.text), work.binary);
        break;
    case Kind::Timer:
        timer_tick();
        break;
    case Kind::Capture:
        if (work.generation == connection_ && capture_->active() && !stopped_)
            drain_capture();
        break;
    case Kind::Disconnect:
        if (work.generation == connection_ && state().status != CallState::Ended) {
            if (work.overflow)
                alert("call receive backpressure");
            reconnect(work.overflow);
        }
        break;
    case Kind::UplinkError:
        if (work.generation == connection_ && state().status != CallState::Ended) {
            alert("call capture/uplink failed");
            terminate_session("uplink_error");
        }
        break;
    case Kind::Control: {
        std::unique_lock lock(session_->mutex);
        if (!work.identity || !auth_session::matches(*auth_, *session_, *work.identity)) {
            lock.unlock();
            alert("authentication identity changed; call control rejected");
            break;
        }
    }
        if (work.action == Action::Start) {
            if (!work.identity)
                throw std::runtime_error("call start identity missing");
            begin_call(std::move(work.text), *work.identity, work.queued_at);
        } else if (work.action == Action::Resume) {
            request_resume(work.text);
        } else if (state().status != CallState::Idle && state().status != CallState::Ended) {
            local_control(work.action, work.value);
        }
        break;
    case Kind::Hangup: {
        std::unique_lock lock(session_->mutex);
        if (!work.identity || !auth_session::matches(*auth_, *session_, *work.identity)) {
            lock.unlock();
            alert("authentication identity changed; call hangup rejected");
            break;
        }
    }
        request_hangup(work.text.empty() ? "user_hangup" : work.text);
        break;
    case Kind::ControlOverflow:
        alert("call control queue full");
        break;
    case Kind::CompletionOverflow:
        // This cannot occur for the bounded active stream set. Do not lose
        // an unknown completion silently or throw into an audio callback.
        alert("call completion queue full");
        if (state().status != CallState::Idle && state().status != CallState::Ended)
            terminate_session("completion_overflow");
        break;
    }
}
void CallSession::consume() {
    // ServiceExecutor supplies ResourceScope and holds this module's DSO
    // for the entire task, including time spent waiting on the mailbox.
    while (auto work = mailbox_.wait()) {
        if (stopped_)
            return;
        try {
            dispatch(std::move(*work));
        } catch (const SocketSendError&) {
            try {
                reconnect();
            } catch (...) {
                // Keep the only consumer alive even if a service fails
                // while handling the original transport failure.
                emergency_finish();
            }
        } catch (const std::exception& error) {
            try {
                alert(error.what());
                if (identity_changed())
                    end_identity();
                else
                    terminate_session("protocol_error");
            } catch (...) {
                emergency_finish();
            }
        } catch (...) {
            emergency_finish();
        }
    }
}
void CallSession::emergency_finish() noexcept {
    try {
        terminate_session("protocol_error");
    } catch (...) {
        try {
            clear_session();
            downlink_.reset();
        } catch (...) {
        }
    }
}
void CallSession::supervise() {
    if (!bound_)
        return;
    std::unique_lock lock(session_->mutex, std::try_to_lock);
    if (lock.owns_lock() && bound_ && bound_generation_ != session_->generation && call_identity_ && !revoked_) {
        // Revoke immediately, including while a synchronous subscriber stalls consume().
        revoked_ = true;
        try {
            capture_->stop_capture();
            transport_.close(true);
        } catch (...) {
        }
    }
    mailbox_.tick();
}
void CallSession::start() {
    worker_.submit([this] {
        consume();
    });
}
void CallSession::request_stop() {
    stopped_ = true;
    mailbox_.stop();
}
void CallSession::stop() {
    worker_.stop();
    if (bound_)
        terminate_session("service_stopped");
    transport_.stop();
}
CallState CallSession::state() const {
    std::lock_guard lock(state_mutex_);
    return state_;
}
void CallSession::control(const CallControlEvent& event) {
    if (!bound_)
        return;
    auto snapshot = auth_session::capture(*auth_, session_);
    if (event.action == "mute")
        mailbox_.control(Mailbox::Action::Mute, {}, event.value, snapshot);
    else if (event.action == "barge_in")
        mailbox_.control(Mailbox::Action::BargeIn, {}, false, snapshot);
}
void CallSession::playback_outcome(const AudioPlaybackStateEvent& event) {
    if (bound_)
        if (auto id = completion_id(event.stream_id))
            mailbox_.completion(*id, event.outcome);
}
void CallSession::start_call(std::string character) {
    if (character.empty())
        throw std::invalid_argument("empty character_id");
    const auto snapshot = auth_session::capture(*auth_, session_);
    if (!mailbox_.control(Mailbox::Action::Start, character, false, snapshot))
        throw std::runtime_error("call control queue full or stopped");
}
void CallSession::resume_call(std::string id) {
    auto lock = lock_and_require_identity();
    const auto current = state();
    if (current.call_id.empty() || (!id.empty() && id != current.call_id))
        throw std::invalid_argument("resume requires the current call id");
    if (!mailbox_.control(Mailbox::Action::Resume, current.call_id, false, *call_identity_))
        throw std::runtime_error("call control queue full or stopped");
}
void CallSession::hangup(std::string reason) {
    const auto snapshot = auth_session::capture(*auth_, session_);
    mailbox_.hangup(reason, snapshot);
}
} // namespace agentluo::call::detail
