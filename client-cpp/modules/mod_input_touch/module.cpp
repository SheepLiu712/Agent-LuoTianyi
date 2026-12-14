#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/display_input.hpp>
#include <agentluo/kernel/module.hpp>
#include <chrono>
#include <map>
#include <stdexcept>
#include <thread>
#include <utility>
#include <vector>

namespace agentluo::touch_detail {
using Contact = TouchContactEvent;
using Pointer = DisplayInputEvent;
using Clock = std::chrono::steady_clock;

class Contacts {
    using Key = std::pair<std::int64_t, std::int64_t>;
    struct Active {
        Contact contact;
        Clock::time_point updated;
    };
    std::map<Key, Active> active_;
    std::shared_ptr<IDisplayInputRouter> router_;

    void send(const Contact& contact, Pointer::Kind kind) {
        Pointer event;
        event.kind = kind;
        event.button = 1;
        event.touch_id = contact.touch_id;
        event.finger_id = contact.finger_id;
        event.pressure = contact.pressure;
        event.width = contact.drawable_width;
        event.height = contact.drawable_height;
        event.norm_x = contact.norm_x;
        event.norm_y = contact.norm_y;
        event.x = event.norm_x * event.width;
        event.y = event.norm_y * event.height;
        router_->dispatch_input(event);
    }
    void cancel(const Key& key) {
        auto removed = active_.extract(key);
        if (!removed.empty())
            send(removed.mapped().contact, Pointer::Kind::PointerCancel);
    }

  public:
    explicit Contacts(std::shared_ptr<IDisplayInputRouter> router) : router_(std::move(router)) {
        if (!router_)
            throw std::runtime_error("display input router unavailable");
    }
    void reset() {
        // Listeners may publish another contact synchronously.
        auto previous = std::exchange(active_, {});
        for (const auto& [key, active] : previous)
            send(active.contact, Pointer::Kind::PointerCancel);
    }
    void expire() {
        if (active_.empty())
            return;
        const auto cutoff = Clock::now() - std::chrono::seconds(30);
        std::vector<Key> expired;
        for (const auto& [key, active] : active_)
            if (active.updated <= cutoff)
                expired.push_back(key);
        for (const auto& key : expired)
            cancel(key);
    }
    void receive(const Contact& contact) {
        if (contact.kind == Contact::Kind::CancelAll)
            return reset();
        const Key key{contact.touch_id, contact.finger_id};
        const auto found = active_.find(key);
        if (found != active_.end() && contact.timestamp_ns && contact.timestamp_ns < found->second.contact.timestamp_ns)
            return;
        auto valid = [](float value) {
            return value >= 0.f && value <= 1.f;
        };
        if (contact.kind == Contact::Kind::Cancel || !valid(contact.norm_x) || !valid(contact.norm_y) ||
            !valid(contact.pressure) || contact.drawable_width <= 0 || contact.drawable_height <= 0)
            return cancel(key);
        if (contact.kind == Contact::Kind::Down) {
            cancel(key);
            active_[key] = {contact, Clock::now()};
            send(contact, Pointer::Kind::PointerDown);
        } else if (found != active_.end()) {
            if (contact.kind == Contact::Kind::Move) {
                found->second = {contact, Clock::now()};
                send(contact, Pointer::Kind::PointerMove);
            } else {
                active_.erase(found);
                send(contact, Pointer::Kind::PointerUp);
            }
        }
    }
};

class TouchModule final : public IModule {
    ModuleContext* context_{};
    std::shared_ptr<Contacts> contacts_;
    EventBus::Subscription subscription_;

  public:
    ModuleManifest manifest() const override {
        ModuleManifest manifest{"input_touch"};
        manifest.service_dependencies = {{IDisplayInputRouter::kServiceId, 1, true}};
        manifest.needs_main_thread_tick = true;
        return manifest;
    }
    void init(ModuleContext& context) override {
        context_ = &context;
    }
    void start() override {
        contacts_ = std::make_shared<Contacts>(context_->services().find<IDisplayInputRouter>());
        const std::weak_ptr<Contacts> weak = contacts_;
        const auto owner = std::this_thread::get_id();
        const auto dispatcher = context_->owner_dispatcher();
        subscription_ = context_->event_bus().subscribe<Contact>([weak, owner, dispatcher](const Contact& contact) {
            auto deliver = [weak, contact] {
                if (auto contacts = weak.lock())
                    contacts->receive(contact);
            };
            if (std::this_thread::get_id() == owner)
                deliver();
            else
                dispatcher->post(std::move(deliver));
        });
    }
    void tick(double) override {
        contacts_->expire();
    }
    void stop() override {
        subscription_.reset();
        if (auto contacts = std::move(contacts_))
            contacts->reset();
    }
    void shutdown() override {
        stop();
        context_ = nullptr;
    }
};
} // namespace agentluo::touch_detail

#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(agentluo::touch_detail::TouchModule)
#else
extern "C" agentluo::IModule* agentluo_create_input_touch() {
    return new agentluo::touch_detail::TouchModule;
}
#endif
