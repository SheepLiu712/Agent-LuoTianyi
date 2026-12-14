/**
 * 依赖 JSON 与标准文件流，在复制或解析前限制 UI 数据的字节、字段及结构成本。
 */
#pragma once
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <string>
#include <array>
#include <filesystem>
#include <fstream>
#include <memory>
#include <mutex>
#include <stdexcept>

namespace agentluo::ui_shell {
inline constexpr std::size_t kMaxUiFieldBytes = 16 * 1024;
inline constexpr std::size_t kMaxUiDocumentBytes = 256 * 1024;
inline constexpr std::size_t kMaxUiFileBytes = 64 * 1024;
inline constexpr std::size_t kMaxUiPlugins = 64;
inline constexpr std::size_t kMaxUiPluginBytes = 1024 * 1024;
inline constexpr std::size_t kMaxUiImportBytes = 1024 * 1024;

// 计入容器节点及键的保守成本；不生成 dump 临时副本。它不是进程 RSS 限额。
inline std::size_t json_memory_cost(const Json& value, std::size_t limit, std::size_t field_limit = kMaxUiFieldBytes) {
    std::size_t used = 0;
    const auto charge = [&](std::size_t bytes) {
        if (bytes > limit - used)
            throw std::length_error("UI JSON exceeds byte budget");
        used += bytes;
    };
    const auto visit = [&](const auto& self, const Json& node, unsigned depth) -> void {
        if (depth > 32)
            throw std::length_error("UI JSON exceeds depth budget");
        charge(128);
        if (node.is_string()) {
            const auto& text = node.get_ref<const std::string&>();
            if (text.size() > field_limit)
                throw std::length_error("UI JSON field exceeds byte budget");
            charge(text.capacity() + 1);
        } else if (node.is_binary()) {
            throw std::length_error("UI JSON binary is unsupported");
        } else if (node.is_structured()) {
            if (node.is_array()) {
                const auto capacity = node.get_ref<const Json::array_t&>().capacity();
                if (capacity > (limit - used) / sizeof(Json))
                    throw std::length_error("UI JSON array capacity exceeds byte budget");
                charge(capacity * sizeof(Json));
            }
            for (auto iterator = node.begin(); iterator != node.end(); ++iterator) {
                if (node.is_object()) {
                    if (iterator.key().size() > field_limit)
                        throw std::length_error("UI JSON key exceeds byte budget");
                    charge(iterator.key().capacity() + 65);
                }
                self(self, iterator.value(), depth + 1);
            }
        }
    };
    visit(visit, value, 0);
    return used;
}

class UiByteBudget {
    struct State {
        std::mutex mutex;
        std::size_t bytes{};
        std::size_t jobs{};
    };
    struct Ticket {
        std::shared_ptr<State> state;
        std::size_t bytes{};
        bool active{};
        ~Ticket() {
            if (!active)
                return;
            std::lock_guard lock(state->mutex);
            state->bytes -= bytes;
            --state->jobs;
        }
    };
    std::shared_ptr<State> state_ = std::make_shared<State>();
    const std::size_t max_bytes_, max_jobs_;

  public:
    UiByteBudget(std::size_t max_bytes, std::size_t max_jobs) : max_bytes_(max_bytes), max_jobs_(max_jobs) {
    }
    std::shared_ptr<void> reserve(std::size_t bytes) {
        auto ticket = std::make_shared<Ticket>();
        ticket->state = state_;
        ticket->bytes = bytes;
        std::lock_guard lock(state_->mutex);
        if (state_->jobs >= max_jobs_ || bytes > max_bytes_ - state_->bytes)
            throw std::length_error("UI byte budget exhausted");
        state_->bytes += bytes;
        ++state_->jobs;
        ticket->active = true;
        return ticket;
    }
};

class UiActionBudget {
  public:
    static constexpr std::size_t kMaxBytes = 256 * 1024;

  private:
    UiByteBudget budget_{kMaxBytes, 64};

  public:
    std::shared_ptr<void> reserve(const std::string& action, const Json& payload) {
        if (action.size() > 256)
            throw std::length_error("UI action name exceeds byte budget");
        // 含执行中任务以及调用服务时的 payload 临时副本；票据随最后一个任务副本释放。
        const auto bytes = 2 * json_memory_cost(payload, 64 * 1024) + 2 * action.size() + 1024;
        return budget_.reserve(bytes);
    }
};

inline Json read_ui_json(const std::filesystem::path& path) {
    std::error_code error;
    if (!std::filesystem::is_regular_file(path, error) || error ||
        std::filesystem::file_size(path, error) > kMaxUiFileBytes || error)
        throw std::length_error("UI JSON file exceeds byte budget or is not regular");
    std::ifstream input(path, std::ios::binary);
    if (!input)
        throw std::runtime_error("cannot open UI JSON file");
    std::string bytes;
    std::array<char, 4096> chunk{};
    while (input) {
        input.read(chunk.data(), chunk.size());
        const auto count = static_cast<std::size_t>(input.gcount());
        if (count > kMaxUiFileBytes - bytes.size())
            throw std::length_error("UI JSON file grew beyond byte budget");
        bytes.append(chunk.data(), count);
    }
    if (!input.eof())
        throw std::runtime_error("cannot read UI JSON file");
    std::size_t nodes = 0;
    auto document = Json::parse(bytes, [&](int depth, Json::parse_event_t, Json&) {
        if (depth > 32 || (++nodes > 8192))
            throw std::length_error("UI JSON file exceeds structural budget");
        return true;
    });
    (void)json_memory_cost(document, kMaxUiDocumentBytes);
    return document;
}
} // 命名空间 agentluo::ui_shell
