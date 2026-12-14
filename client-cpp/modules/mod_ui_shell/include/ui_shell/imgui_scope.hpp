/**
 * 依赖 ImGui，封装窗口、ID、字体与样式栈的成对释放，保障异常路径的绘制作用域平衡。
 */
#pragma once
#include <imgui.h>

namespace agentluo::ui_shell::detail {
struct FontScope {
    explicit FontScope(float size_px) {
        ImGui::PushFont(nullptr, size_px);
    }
    ~FontScope() {
        ImGui::PopFont();
    }
    FontScope(const FontScope&) = delete;
    FontScope& operator=(const FontScope&) = delete;
};
struct IdScope {
    explicit IdScope(const char* id) {
        ImGui::PushID(id);
    }
    explicit IdScope(int id) {
        ImGui::PushID(id);
    }
    ~IdScope() {
        ImGui::PopID();
    }
    IdScope(const IdScope&) = delete;
    IdScope& operator=(const IdScope&) = delete;
};
struct EndScope {
    enum Kind {
        Window,
        Child,
        Table,
        Popup,
        Group,
        TabBar,
        TabItem,
        Disabled
    } kind_;
    ~EndScope() {
        switch (kind_) {
        case Window:
            ImGui::End();
            break;
        case Child:
            ImGui::EndChild();
            break;
        case Table:
            ImGui::EndTable();
            break;
        case Popup:
            ImGui::EndPopup();
            break;
        case Group:
            ImGui::EndGroup();
            break;
        case TabBar:
            ImGui::EndTabBar();
            break;
        case TabItem:
            ImGui::EndTabItem();
            break;
        case Disabled:
            ImGui::EndDisabled();
            break;
        }
    }
};
struct ColorScope {
    explicit ColorScope(ImGuiCol index, ImVec4 value) {
        ImGui::PushStyleColor(index, value);
    }
    ~ColorScope() {
        ImGui::PopStyleColor();
    }
    ColorScope(const ColorScope&) = delete;
    ColorScope& operator=(const ColorScope&) = delete;
};
struct StyleScope {
    StyleScope(ImGuiStyleVar index, float value) {
        ImGui::PushStyleVar(index, value);
    }
    StyleScope(ImGuiStyleVar index, ImVec2 value) {
        ImGui::PushStyleVar(index, value);
    }
    ~StyleScope() {
        ImGui::PopStyleVar();
    }
    StyleScope(const StyleScope&) = delete;
    StyleScope& operator=(const StyleScope&) = delete;
};
} // 命名空间 agentluo::ui_shell::detail
