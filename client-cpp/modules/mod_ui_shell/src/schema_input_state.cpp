#include <algorithm>
#include <cmath>
#include <cstring>
#include <functional>
#include <tuple>
#include <ui_shell/imgui_scope.hpp>
#include <ui_shell/memory_budget.hpp>
#include <ui_shell/schema_renderer.hpp>

namespace agentluo::ui_shell {
using namespace detail;
UiSchemaRenderer::Input* UiSchemaRenderer::input(const std::string& scope, const std::string& path, const Json& value) {
    if (scope.size() > 256 || path.size() > 2048 || value.is_structured()) {
        budget_limited_ = true;
        return nullptr;
    }
    const auto source_bytes = json_memory_cost(value, kMaxUiDocumentBytes);
    const auto initial = value.is_string()    ? value.get<std::string>()
                         : value.is_boolean() ? std::string{}
                                              : value.dump();
    if (initial.size() > kMaxUiFieldBytes) {
        budget_limited_ = true;
        return nullptr;
    }
    // 固定字段缓冲避免 ImGui 扩容的双份峰值；开关无需文本编辑空间。
    const std::size_t buffer_bytes = value.is_boolean() ? 1 : std::max<std::size_t>(4097, initial.size() + 1);
    auto charged_bytes = 2 * buffer_bytes + 2 * source_bytes + 2 * path.size() + 512;
    auto scope_iterator = inputs_.find(scope);
    std::size_t total_bytes = 0;
    for (const auto& [id, entries] : inputs_) {
        (void)entries;
        total_bytes += input_state_bytes(id);
    }
    const auto scope_bytes = input_state_bytes(scope);
    const auto scope_overhead = scope_iterator == inputs_.end() ? scope.size() + 128 : 0;
    if (scope_iterator == inputs_.end() || !scope_iterator->second.contains(path)) {
        if ((scope_iterator == inputs_.end() && inputs_.size() >= 64) ||
            charged_bytes + scope_overhead > kScopeStateBytes - scope_bytes ||
            charged_bytes + scope_overhead > kTotalStateBytes - total_bytes) {
            budget_limited_ = true;
            return nullptr; // 最近草稿不因新字段抢占而被静默删除。
        }
    }
    auto& entries = inputs_[scope];
    auto& result = entries[path];
    result.last_seen_ = ImGui::GetTime();
    // 提供方快照不变时保留本地编辑；后端值变化时以后端为准。
    if (result.buffer_.empty() || (!result.editing_ && result.source_ != value)) {
        const auto previous_charge = result.charged_bytes_;
        charged_bytes = std::max(charged_bytes, previous_charge);
        if (charged_bytes > previous_charge && (charged_bytes - previous_charge > kScopeStateBytes - scope_bytes ||
                                                charged_bytes - previous_charge > kTotalStateBytes - total_bytes)) {
            budget_limited_ = true;
            return &result;
        }
        if (buffer_bytes > result.buffer_.size())
            result.buffer_ = std::vector<char>(buffer_bytes);
        std::copy(initial.begin(), initial.end(), result.buffer_.begin());
        result.buffer_[initial.size()] = '\0';
        result.source_ = value;
        result.charged_bytes_ = charged_bytes;
        result.toggle_ = value.is_boolean() && value.get<bool>();
    }
    return &result;
}
std::size_t UiSchemaRenderer::input_state_bytes(const std::string& scope) const {
    if (std::this_thread::get_id() != owner_)
        throw std::logic_error("schema state requires owner thread");
    const auto found = inputs_.find(scope);
    if (found == inputs_.end())
        return 0;
    std::size_t bytes = scope.size() + 128;
    for (const auto& [path, state] : found->second) {
        (void)path;
        bytes += state.charged_bytes_;
    }
    return bytes;
}
std::size_t UiSchemaRenderer::input_state_count(const std::string& scope) const {
    if (std::this_thread::get_id() != owner_)
        throw std::logic_error("schema state requires owner thread");
    const auto found = inputs_.find(scope);
    return found == inputs_.end() ? 0 : found->second.size();
}
void UiSchemaRenderer::retain_scopes(const std::set<std::string>& scopes) {
    if (std::this_thread::get_id() != owner_)
        throw std::logic_error("schema state requires owner thread");
    std::erase_if(inputs_, [&](const auto& pair) {
        return !scopes.contains(pair.first);
    });
}
} // namespace agentluo::ui_shell
