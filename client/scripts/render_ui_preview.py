#!/usr/bin/env python3
"""Render an offline inventory of the PySide6 desktop GUI.

The script imports the GUI from ``--source`` (normally a git-archived ``client``
directory), replaces the transport and Live2D boundary with deterministic fakes,
and captures each top-level window and representative display state.  It never
starts the microphone, Live2D runtime, or a real HTTP/WebSocket request.

Example::

    python client/scripts/render_ui_preview.py \
      --source C:/tmp/luotianyi-ui-dev/client \
      --output .artifacts/ui-style/before
"""

from __future__ import annotations

import argparse
import json
import os
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable

# Qt must use a headless backend before QApplication is created.  Respect an
# explicitly supplied platform, but default to offscreen for CI and snapshots.
os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
os.environ.setdefault("QT_FONT_DPI", "96")
os.environ.setdefault("QT_QPA_FONTDIR", "C:/Windows/Fonts")


@dataclass
class FakeDynamicRequest:
    action: str
    context: tuple
    values: dict[str, Any]
    result_factory: Callable[[str, dict[str, Any]], tuple[bool, str, dict[str, Any]]]
    hold: bool = False

    def execute(self, cancelled):
        if self.hold:
            cancelled.wait(10)
        if cancelled.is_set():
            return False, "cancelled", {}
        return self.result_factory(self.action, self.values)


class FakeNetwork:
    """Small in-memory replacement for NetworkClient used by GUI dialogs."""

    base_url = "https://preview.invalid"

    def __init__(self, *, feed_state="loaded", comments_state="loaded", hold_actions=()):
        self.feed_state = feed_state
        self.comments_state = comments_state
        self.hold_actions = set(hold_actions)
        self._context = ("preview-user", "preview-token")
        self.preferences = {
            "relationship": "知己",
            "speaking_style": "温柔可人",
            "#sym:personality_text": "温柔、耐心、善解人意",
            "custom_context": "一起听歌，也可以安静陪伴。",
        }
        self.posted_preferences: list[dict] = []
        self._dynamics = [
            {
                "id": "dynamic-1",
                "author_type": "agent",
                "author_name": "天依",
                "source_type": "diary",
                "created_at": "2026-04-07T09:30:00+08:00",
                "content": "今天也要和你一起听喜欢的歌。",
                "allow_comment": True,
            },
            {
                "id": "dynamic-2",
                "author_type": "user",
                "author_name": "预览用户",
                "source_type": "user_post",
                "created_at": "2026-04-06T18:20:00+08:00",
                "content": "把离屏预览中的每个状态都检查一遍。",
                "allow_comment": False,
            },
            {
                "id": "dynamic-3",
                "author_type": "system",
                "author_name": "系统",
                "source_type": "system_notice",
                "created_at": "2026-04-05T12:00:00+08:00",
                "content": "这是一个不会发出真实请求的本地动态。",
                "allow_comment": False,
            },
        ]
        self._comments = [
            {
                "id": "comment-1",
                "author_type": "user",
                "author_name": "预览用户",
                "created_at": "2026-04-07T10:00:00+08:00",
                "content": "看起来很棒！",
            },
            {
                "id": "comment-2",
                "author_type": "agent",
                "author_name": "天依",
                "created_at": "2026-04-07T10:01:00+08:00",
                "content": "谢谢你的留言呀。",
            },
        ]

    def account_context(self):
        return self._context

    def cached_reply(self, _uuid):
        # Previews have no persisted replies or audio cache to restore.
        return None

    def dynamic_unread_request(self):
        # Returning None keeps ChatWidget's periodic badge refresh offline.
        return None

    def get_preferences(self):
        return dict(self.preferences)

    def overwrite_preferences(self, values):
        self.posted_preferences.append(dict(values))
        self.preferences.update(values)
        return {"status": "success"}

    def prepare_dynamic_request(self, action, **values):
        return FakeDynamicRequest(action, self._context, values, self._dynamic_result, action in self.hold_actions)

    def _dynamic_result(self, action, values):
        if action == "list":
            if self.feed_state == "error":
                return False, "离线预览：请求失败", {}
            items = [] if self.feed_state == "empty" else list(self._dynamics)
            return True, "", {"items": items, "next_cursor": None, "has_more": False}
        if action == "comments":
            if self.comments_state == "error":
                return False, "离线预览：评论加载失败", {}
            return True, "", {"items": list(self._comments)}
        if action in {"read", "post", "comment"}:
            return True, "", {"status": "success"}
        return False, "unsupported preview request", {}


class PreviewRequest:
    def __init__(self, action: str, values: dict[str, Any]):
        self.action = action
        self.values = values
        self.context = ()

    def execute(self, cancelled):
        # Busy snapshots use the real WindowOperation; close/reject cancels it.
        cancelled.wait(10)
        return False, "cancelled", {}


def _parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--source",
        type=Path,
        default=None,
        help="client source directory to import (default: this script's ../)",
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=Path(".artifacts/ui-style/preview"),
        help="directory for PNG files and manifest.json",
    )
    return parser.parse_args()


def _source_dir(value: Path | None) -> Path:
    if value is None:
        return Path(__file__).resolve().parents[1]
    source = value.expanduser().resolve()
    if not (source / "src" / "gui").is_dir():
        raise SystemExit(f"--source must be a client directory containing src/gui: {source}")
    return source


def _fake_binder(AgentBinder, ConversationItem):
    history = [
        ConversationItem("2026-04-07 09:00:00", "user", "text", "早上好，今天也一起加油！", "u-1"),
        ConversationItem("2026-04-07 09:00:04", "agent", "text", "早上好呀！离屏预览也要元气满满。", "a-1"),
        ConversationItem("2026-04-07 09:01:00", "user", "image", "res/gui/tianyi_icon.png", "u-2"),
    ]
    counter = {"value": 0}

    def next_id(prefix="preview"):
        counter["value"] += 1
        return f"{prefix}-{counter['value']}"

    def history_callback(_count, _end):
        return list(history), -1

    def make_request(action, **values):
        return PreviewRequest(action, values)

    def apply_request(_request, _result):
        return True, "ok"

    return AgentBinder(
        send_text_callback=lambda _text: next_id("text"),
        send_image_callback=lambda _path, **_kwargs: next_id("image"),
        send_typing_callback=lambda **_kwargs: None,
        send_touch_callback=lambda *_args, **_kwargs: None,
        play_local_tts_callback=lambda _uuid: False,
        stop_local_tts_callback=lambda: False,
        set_volume_callback=lambda _value: None,
        fetch_history_callback=history_callback,
        set_model_callback=lambda _model: None,
        auto_login_callback=lambda _username, _token: False,
        login_callback=lambda *_args, **_kwargs: (False, "offline preview"),
        register_callback=lambda *_args, **_kwargs: (False, "offline preview"),
        reset_account_callback=lambda *_args, **_kwargs: (False, "offline preview"),
        send_proactive_text_callback=lambda _text: next_id("proactive"),
        set_base_url_callback=lambda *_args, **_kwargs: None,
        send_image_selecting_callback=lambda: None,
        send_image_selecting_cancel_callback=lambda: None,
        is_server_audio_active_callback=lambda: False,
        prepare_account_callback=make_request,
        apply_account_callback=apply_request,
        account_context_callback=lambda: (),
    )


def _install_imports(source: Path):
    """Import source GUI modules only after putting the requested source first."""
    source_text = str(source)
    while source_text in sys.path:
        sys.path.remove(source_text)
    sys.path.insert(0, source_text)
    os.chdir(source)

    # Importing src.live2d itself is harmless, but constructing its model would
    # initialize the native runtime.  Patch the package export before src.gui
    # imports ``Live2dModel`` into main_ui.
    import src.live2d as live2d_package

    # isort: split
    from PySide6.QtCore import Qt
    from PySide6.QtWidgets import QWidget

    class _FakeLive2DWidget(QWidget):
        def __init__(self, _config, agent_binder, parent=None):
            super().__init__(parent)
            self._thinking_visible = False
            self.setAttribute(Qt.WidgetAttribute.WA_TranslucentBackground)
            self.setStyleSheet("background: transparent;")
            self.setMinimumSize(1, 1)
            # Keep the signal connection expected by the real widget without
            # creating any model or renderer.
            try:
                agent_binder.expression_signal.connect(lambda _expression: None)
            except Exception:
                pass

        def set_thinking_visible(self, visible):
            self._thinking_visible = bool(visible)
            self.update()

    live2d_package.Live2dModel = lambda _config: None
    import src.gui.main_ui as main_ui

    # MainWindow resolves this name at runtime; a QWidget keeps screenshots
    # deterministic and guarantees no OpenGL/Live2D startup.
    main_ui.Live2DWidget = _FakeLive2DWidget
    import src.gui.llm_settings_dialog as llm_module
    import src.gui.login_dialog as login_module
    from src.gui.binder import AgentBinder
    from src.gui.chat_bubble import ChatImageBubble, ChatTextBubble, SystemMessage
    from src.gui.dynamics_dialog import DynamicEditorDialog, DynamicsDialog
    from src.gui.llm_settings_dialog import LLMSettingsDialog
    from src.gui.login_dialog import LoginDialog
    from src.gui.preferences_dialog import PreferencesDialog
    from src.types import ConversationItem

    return {
        "main_ui": main_ui,
        "MainWindow": main_ui.MainWindow,
        "AgentBinder": AgentBinder,
        "ChatImageBubble": ChatImageBubble,
        "ChatTextBubble": ChatTextBubble,
        "SystemMessage": SystemMessage,
        "DynamicEditorDialog": DynamicEditorDialog,
        "DynamicsDialog": DynamicsDialog,
        "LLMSettingsDialog": LLMSettingsDialog,
        "LoginDialog": LoginDialog,
        "PreferencesDialog": PreferencesDialog,
        "ConversationItem": ConversationItem,
        "login_module": login_module,
        "llm_module": llm_module,
    }


def _drain_events(app):
    from PySide6.QtTest import QTest

    for _ in range(8):
        app.processEvents()
        QTest.qWait(20)


def _clear_focus(app):
    app.processEvents()
    focused = app.focusWidget()
    if focused is not None:
        focused.clearFocus()


def _capture_transient(app, opener, snapshot, *, popup=False):
    """Close modal/popup windows even when capture fails; propagate Qt callback errors."""
    from PySide6.QtCore import QTimer

    errors, completed = [], []

    def capture_and_close():
        child = app.activePopupWidget() if popup else app.activeModalWidget()
        try:
            if child is None:
                raise RuntimeError("expected an actual popup/dialog from the requested GUI entry")
            snapshot(child)
            completed.append(True)
        except Exception as exc:
            errors.append(exc)
        finally:
            if child is not None:
                child.close() if popup else child.reject()

    QTimer.singleShot(60, capture_and_close)
    opener()
    _drain_events(app)
    if errors:
        raise RuntimeError("transient GUI capture failed") from errors[0]
    if not completed:
        raise RuntimeError("the GUI entry did not present the expected dialog/popup")


def _layout_metadata(widget):
    from PySide6.QtCore import QPoint, QRect
    from PySide6.QtWidgets import QWidget

    names = ("l_username", "l_password", "l_auto_login", "l_btn", "reset_btn", "server_btn",
             "r_username", "r_password", "r_confirm_password", "r_invite", "r_btn", "input_box",
             "send_button", "picture_btn", "volume_btn", "settings_btn", "dynamic_btn", "save_btn",
             "retry_btn", "refresh_btn", "refresh_button", "add_dynamic_button", "comment_button",
             "comment_input", "publish_button", "exit_button", "input")
    owners = [widget, getattr(widget, "chat_widget", None)]
    roles = {id(getattr(owner, name)): name for owner in owners if owner is not None
             for name in names if isinstance(getattr(owner, name, None), QWidget)}
    controls = []
    for control in [widget, *widget.findChildren(QWidget)]:
        if control.window() != widget.window() or not control.isVisibleTo(widget):
            continue
        point = control.mapTo(widget, QPoint(0, 0))
        rect = QRect(point, control.size())
        scroll_clipped = False
        ancestor = control.parentWidget()
        while ancestor is not None and ancestor != widget:
            if ancestor.objectName() == "qt_scrollarea_viewport":
                local_rect = QRect(control.mapTo(ancestor, QPoint(0, 0)), control.size())
                scroll_clipped = not ancestor.rect().contains(local_rect)
                break
            ancestor = ancestor.parentWidget()
        controls.append({"role": roles.get(id(control), ""), "class": type(control).__name__,
                         "object_name": control.objectName(), "rect": [rect.x(), rect.y(), rect.width(), rect.height()],
                         "enabled": control.isEnabled(), "outside_capture_bounds": not widget.rect().contains(rect),
                         "scroll_clipped": scroll_clipped})
    named = {item["role"]: item["rect"] for item in controls if item["role"]}
    gaps = {}
    if "l_btn" in named and "l_auto_login" in named:
        gaps["auto_login_to_primary"] = named["l_btn"][1] - (named["l_auto_login"][1] + named["l_auto_login"][3])
    if "l_btn" in named and "reset_btn" in named and "server_btn" in named:
        gaps["auxiliary_same_row"] = named["reset_btn"][1] == named["server_btn"][1]
        gaps["primary_to_auxiliary"] = min(named["reset_btn"][1], named["server_btn"][1]) - (named["l_btn"][1] + named["l_btn"][3])
    return {"controls": controls, "measured_gaps": gaps,
            "note": "Scroll-content clipping is recorded separately and is not automatically a layout defect."}


def _capture(app, output: Path, manifest: list[dict], name: str, widget, state: str, source: Path):
    from PySide6.QtTest import QTest

    app.processEvents()
    QTest.qWait(80)
    app.processEvents()
    path = output / f"{name}.png"
    image = widget.grab()
    if image.isNull() or not image.save(str(path), "PNG"):
        raise RuntimeError(f"failed to capture {name} from {type(widget).__name__}")
    manifest.append(
        {
            "name": name,
            "file": path.name,
            "widget": type(widget).__name__,
            "state": state,
            "source": str(source),
            "size": {"width": image.width(), "height": image.height()},
            "environment": {"font_family": app.font().family(), "font_point_size": app.font().pointSizeF(),
                            "qt_style": app.style().objectName(), "logical_dpi": [widget.logicalDpiX(), widget.logicalDpiY()],
                            "device_pixel_ratio": image.devicePixelRatio(), "platform": app.platformName()},
            "layout": _layout_metadata(widget),
        }
    )


def _show(widget):
    widget.show()
    widget.raise_()
    widget.activateWindow()


def _fill_account(dialog, index):
    if index == 0:
        dialog.l_username.setText("preview-user")
        dialog.l_password.setText("preview-password")
        dialog.l_auto_login.setChecked(True)
    else:
        dialog.r_username.setText("preview-user")
        dialog.r_password.setText("preview-password")
        dialog.r_confirm_password.setText("preview-password")
        dialog.r_invite.setText("preview-invite")


def _capture_login_states(app, output, manifest, gui, source):
    from PySide6.QtWidgets import QLineEdit, QPushButton

    LoginDialog = gui["LoginDialog"]
    binder = gui["binder"]
    login = LoginDialog(binder)  # Preserve this source version's actual design size.
    _show(login)
    for index, name in enumerate(("login", "register")):
        login.tabs.setCurrentIndex(index)
        _clear_focus(app)
        _capture(app, output, manifest, name, login, "empty account form; focus cleared", source)
        field = login.l_username if index == 0 else login.r_password
        field.setFocus()
        _capture(app, output, manifest, f"{name}_focus", login, "native field focus", source)
        _fill_account(login, index)
        _clear_focus(app)
        _capture(app, output, manifest, f"{name}_filled", login, "synthetic input; no submission", source)

    login.tabs.setCurrentIndex(0)
    login.l_username.clear()
    login.l_password.clear()
    _capture_transient(app, login.do_login,
                       lambda box: _capture(app, output, manifest, "account_validation", box,
                                            "real empty-login validation; Qt standard message box", source))

    for name, opener in (("reset_account", login.open_reset_account_dialog),
                         ("server_settings", login.open_server_settings_dialog)):
        def child_snapshots(child, name=name):
            fields = child.findChildren(QLineEdit)
            fields[0].setFocus()
            _capture(app, output, manifest, name, child, "account child dialog; first field focused", source)
            values = (["preview-invite", "preview-user", "preview-password", "preview-password"]
                      if name == "reset_account" else ["https://preview.invalid"])
            for field, value in zip(fields, values):
                field.setText(value)
            child.findChildren(QPushButton)[0].click()
            _capture(app, output, manifest, f"{name}_busy", child,
                     "real account request pending; fake request held until dialog cancellation", source)
        _capture_transient(app, opener, child_snapshots)

    login.close()
    login.deleteLater()
    _drain_events(app)
    for index, name in enumerate(("login_busy", "register_busy")):
        busy = LoginDialog(binder)
        busy.tabs.setCurrentIndex(index)
        _fill_account(busy, index)
        _show(busy)
        (busy.l_btn if index == 0 else busy.r_btn).click()
        _capture(app, output, manifest, name, busy, "real WindowOperation busy; no account service", source)
        busy.close()
        busy.deleteLater()
        _drain_events(app)


def _capture_dialog_states(app, output, manifest, gui, source, network):
    PreferencesDialog = gui["PreferencesDialog"]
    DynamicsDialog = gui["DynamicsDialog"]
    DynamicEditorDialog = gui["DynamicEditorDialog"]
    LLMSettingsDialog = gui["LLMSettingsDialog"]

    preferences = PreferencesDialog(network)
    _show(preferences)
    _capture(app, output, manifest, "preferences_loaded", preferences, "loaded preferences", source)
    preferences.relationship_combo.setEditText("一起探索音乐的伙伴")
    preferences.custom_context_input.setPlainText("一段较长的模拟编辑内容。\n第二行用于检查文本区内边距与段落。")
    preferences.personality_input.setFocus()
    _capture(app, output, manifest, "preferences_edited", preferences, "edited form and focus", source)
    _capture_transient(app, preferences.relationship_combo.showPopup,
                       lambda popup: _capture(app, output, manifest, "preferences_combo_popup", popup,
                                              "actual editable relationship combo popup", source), popup=True)
    preferences.network_client.overwrite_preferences = lambda _values: {"status": "error", "message": "离线预览：保存失败"}
    _capture_transient(app, preferences.on_save,
                       lambda box: _capture(app, output, manifest, "preferences_save_failure", box,
                                            "real save-failure Qt standard message box", source))
    preferences.close()

    class FailedNetwork(FakeNetwork):
        def get_preferences(self):
            raise RuntimeError("offline preview request blocked")

    failed_preferences = PreferencesDialog(FailedNetwork())
    _show(failed_preferences)
    _capture(app, output, manifest, "preferences_load_failed", failed_preferences, "load failure with retry", source)
    failed_preferences.close()

    dynamics = DynamicsDialog(network)
    _show(dynamics)
    # Constructor schedules list loading; processing events allows both list and
    # comments workers to settle before the feed snapshot.
    for _ in range(8):
        app.processEvents()
        from PySide6.QtTest import QTest

        QTest.qWait(35)
    _capture(app, output, manifest, "dynamics_feed", dynamics, "feed loaded with selected post and comments", source)
    dynamics.dynamic_list.setCurrentRow(1)
    _drain_events(app)
    _capture(app, output, manifest, "dynamics_comments_disabled", dynamics, "selected post does not allow comments", source)
    network.comments_state = "error"
    dynamics.dynamic_list.setCurrentRow(0)
    _drain_events(app)
    _capture(app, output, manifest, "dynamics_comments_error", dynamics, "real comment-load failure presentation", source)
    network.comments_state = "loaded"

    editor = DynamicEditorDialog(lambda _content, _editor: False, dynamics)
    _show(editor)
    _capture(app, output, manifest, "dynamic_editor", editor, "new dynamic editor", source)

    _capture_transient(app, editor._publish,
                       lambda box: _capture(app, output, manifest, "dynamic_editor_empty_validation", box,
                                            "real empty-publication information box", source))
    _capture_transient(app, editor.reject,
                       lambda box: _capture(app, output, manifest, "dynamic_editor_exit_confirmation", box,
                                            "actual continue-editing/destructive-exit confirmation", source))
    editor.accept()
    network.hold_actions.add("post")
    pending_editor = DynamicEditorDialog(dynamics.publish_dynamic, dynamics)
    pending_editor.input.setPlainText("离线预览中的待发布动态，不会提交到服务器。")
    _show(pending_editor)
    pending_editor._publish()
    _capture(app, output, manifest, "dynamic_editor_busy", pending_editor,
             "real publish pending; input and primary action disabled", source)
    pending_editor.accept()
    dynamics.close()
    network.hold_actions.discard("post")
    _drain_events(app)
    for feed_state in ("empty", "error"):
        state_dialog = DynamicsDialog(FakeNetwork(feed_state=feed_state))
        _show(state_dialog)
        _drain_events(app)
        _capture(app, output, manifest, f"dynamics_{feed_state}", state_dialog,
                 f"real feed {feed_state} result from in-memory network boundary", source)
        state_dialog.close()
    loading = DynamicsDialog(FakeNetwork(hold_actions={"list"}))
    _show(loading)
    _capture(app, output, manifest, "dynamics_loading", loading, "real initial list request pending", source)
    loading.close()
    _drain_events(app)

    llm = LLMSettingsDialog(network)
    # The method was patched to fill deterministic requirement cards.  Toggle
    # the first card so both disabled and expanded form states are visible.
    if getattr(llm, "_modules", None):
        first = next(iter(llm._modules.values()))
        first["switch"].setChecked(True)
        first["provider_input"].setText("Preview provider")
        first["base_url_input"].setText("https://preview.invalid/v1")
        first["api_key_input"].setText("preview-key")
        first["model_input"].setText("preview-model")
    _show(llm)
    _capture(app, output, manifest, "llm_settings", llm, "requirements cards with one expanded", source)
    for info in llm._modules.values():
        info["switch"].setChecked(False)
    _capture(app, output, manifest, "llm_collapsed", llm, "all modules use server defaults", source)
    for info in llm._modules.values():
        info["switch"].setChecked(True)
    app.processEvents()
    llm._scroll.ensureWidgetVisible(list(llm._modules.values())[-1]["card"], 0, 0)
    _capture(app, output, manifest, "llm_expanded", llm, "all forms expanded; last module and lower fields visible", source)
    first = next(iter(llm._modules.values()))
    first["provider_input"].clear()
    _capture_transient(app, llm._on_save, lambda _box: None)
    _capture(app, output, manifest, "llm_validation_field", llm, "native invalid-field border after validation", source)
    llm.close()
    network.llm_preview_state = "error"
    failed_llm = LLMSettingsDialog(network)
    _show(failed_llm)
    _capture(app, output, manifest, "llm_error", failed_llm,
             "requirements-fetch failure visual fixture; no QNetworkReply/network execution", source)
    failed_llm.close()
    network.llm_preview_state = "loaded"


def _capture_chat_states(app, output, manifest, gui, source, config, live2d_config, binder, network):
    from PySide6.QtGui import QContextMenuEvent, QIcon, QTextCursor

    window = gui["MainWindow"](config, live2d_config, binder, network_client=network)
    _show(window)
    chat = window.chat_widget
    chat.add_message("text", "待发送消息", is_user=True).set_status("waiting")
    chat.add_message("text", "发送失败消息", is_user=True).set_status("failed")
    ready = chat.add_message("text", "可播放语音的回复", conv_uuid="preview-ready")
    ready.add_audio_label()
    ready.set_play_icon()
    playing = chat.add_message("text", "正在播放语音的回复", conv_uuid="preview-playing")
    playing.add_audio_label()
    playing.set_stop_icon()
    chat.add_message("image", "res/gui/preview-missing-image.png", is_user=True)
    chat.input_box.setPlainText("这是尚未发送的模拟输入。\n第二行检查正文行距。\n第三行检查输入区留白。\n第四行较长的模拟输入用于核对右下角发送按钮与正文是否保持足够距离。")
    chat.input_box.setFocus()
    chat.input_box.moveCursor(QTextCursor.MoveOperation.End)
    chat.input_box.ensureCursorVisible()
    # The unread badge fixture changes only existing icon/text, not its backend.
    chat.dynamic_btn.setIcon(QIcon(gui["main_ui"].DYNAMIC_HAS_NEW_ICON_PATH))
    chat.dynamic_btn.setText("99+")
    _capture(app, output, manifest, "main_states", window,
             "input ready; waiting/failed; play/stop icons (no audio); missing image; unread badge visual fixture", source)
    edit = ready.text_edit
    point = edit.rect().center()
    event = QContextMenuEvent(QContextMenuEvent.Reason.Mouse, point, edit.mapToGlobal(point))
    _capture_transient(app, lambda: edit.contextMenuEvent(event),
                       lambda menu: _capture(app, output, manifest, "text_context_menu", menu,
                                             "actual read-only chat text copy/select-all menu", source), popup=True)
    tooltip = gui["main_ui"].CustomToolTip("发送图片")
    _show(tooltip)
    _capture(app, output, manifest, "toolbar_tooltip", tooltip, "existing custom toolbar tooltip", source)
    tooltip.close()
    window.close()
    window.deleteLater()
    _drain_events(app)


def render(source: Path, output: Path) -> list[dict]:
    output.mkdir(parents=True, exist_ok=True)
    gui = _install_imports(source)

    from PySide6.QtGui import QFont, QFontDatabase
    from PySide6.QtWidgets import QApplication

    app = QApplication.instance() or QApplication([])
    font_families = []
    for font_path in (
        Path("C:/Windows/Fonts/msyh.ttc"),
        Path("C:/Windows/Fonts/msyhl.ttc"),
        Path("C:/Windows/Fonts/msyhbd.ttc"),
    ):
        if not font_path.exists():
            continue
        font_id = QFontDatabase.addApplicationFont(str(font_path))
        if font_id >= 0:
            font_families.extend(QFontDatabase.applicationFontFamilies(font_id))
    font_family = next(
        (family for family in ("Microsoft YaHei UI", "Microsoft YaHei") if family in font_families),
        "Microsoft YaHei",
    )
    app.setStyle("Fusion")
    app.setFont(QFont(font_family, 9))
    app.setQuitOnLastWindowClosed(False)

    # Avoid reading or writing local credentials and model configuration during
    # previews.  The dialogs still use their real widgets and validation paths.
    gui["login_module"].credential.load_credentials = lambda: None
    gui["login_module"].credential.save_credentials = lambda *_args, **_kwargs: None
    gui["llm_module"].llm_key_storage.get_llm_modules_config = lambda: {}
    gui["llm_module"].llm_key_storage.save_llm_modules_config = lambda *_args, **_kwargs: False

    def fake_fetch_types(dialog):
        if getattr(dialog.network_client, "llm_preview_state", "loaded") == "error":
            dialog._clear_cards()
            dialog.status_label.setText("获取模型需求失败：离线预览中的连接错误，请重试")
            dialog.save_btn.setEnabled(False)
            return
        dialog._types = [
            {
                "id": "main_chat",
                "name": "主对话模型",
                "description": "离屏预览中的主回复模型",
                "model_kind": "llm",
                "requires_json": False,
                "requires_thinking": False,
            },
            {
                "id": "image_understanding",
                "name": "图片理解模型",
                "description": "离屏预览中的图像理解模型",
                "model_kind": "vlm",
                "requires_json": True,
                "requires_thinking": False,
            },
        ]
        dialog._rebuild_cards()
        dialog._load_modules_from_storage()
        dialog.save_btn.setEnabled(True)
        dialog.status_label.setText("")

    gui["LLMSettingsDialog"]._start_fetch_types = fake_fetch_types

    network = FakeNetwork()
    binder = _fake_binder(gui["AgentBinder"], gui["ConversationItem"])
    # ChatWidget schedules an initial load; return an empty page there and
    # insert the fixed preview rows below exactly once.
    binder.fetch_history_callback = lambda *_args: ([], -1)
    gui["binder"] = binder
    gui["network"] = network

    config = {
        "chat_window": {"font_size": 16, "load_history_num": 20},
        "live2d_container": {
            "live2d_background": {
                "image_path": "res/live2d/backgrounds/bg2.jpg",
            }
        },
    }
    live2d_config = {"model": {"model_path": "unused", "interface_config_path": "unused"}}
    window = gui["MainWindow"](config, live2d_config, binder, network_client=network)
    window.resize(1100, 800)
    _show(window)
    app.processEvents()
    manifest = []
    _clear_focus(app)
    _capture(app, output, manifest, "main_empty", window, "empty history and disabled send action", source)
    # Bypass the initial history worker and feed deterministic rows directly.
    window.chat_widget.on_history_loaded(
        [
            gui["ConversationItem"]("2026-04-07 09:00:00", "user", "text", "早上好，今天也一起加油！", "u-1"),
            gui["ConversationItem"]("2026-04-07 09:00:04", "agent", "text", "早上好呀！离屏预览也要元气满满。", "a-1"),
            gui["ConversationItem"]("2026-04-07 09:01:00", "user", "image", "res/gui/tianyi_icon.png", "u-2"),
        ],
        -1,
    )
    window.chat_widget.add_message("system", "这是离线预览的系统消息")
    window.chat_widget.add_message(
        "text", "这条是较长一点的 Agent 回复，用来检查换行和气泡宽度。", conv_uuid="agent-preview", is_user=False
    )
    _capture(app, output, manifest, "main_filled", window, "filled chat history and system message", source)

    # The Live2D/OpenGL thinking indicator is outside this QWidget preview.
    window.chat_widget.volume_popup.show()
    _capture(app, output, manifest, "volume_popup", window.chat_widget.volume_popup, "volume control popup", source)
    window.chat_widget.volume_popup.hide()

    _capture_transient(app, window.chat_widget.open_settings,
                       lambda menu: _capture(app, output, manifest, "settings_menu", menu,
                                             "actual chat settings menu", source), popup=True)

    # Individual bubbles are useful for style review and avoid hiding small
    # status states inside the full window screenshot.
    bubble_manager = window.chat_widget.playback_manager
    for name, bubble, state in (
        (
            "bubble_user",
            gui["ChatTextBubble"]("用户消息", is_user=True, playback_manager=bubble_manager),
            "user text bubble",
        ),
        (
            "bubble_agent",
            gui["ChatTextBubble"]("天依消息", conv_uuid="agent-bubble", is_user=False, playback_manager=bubble_manager),
            "agent text bubble",
        ),
        ("bubble_system", gui["SystemMessage"]("系统提示消息"), "system message"),
    ):
        _show(bubble)
        _capture(app, output, manifest, name, bubble, state, source)
        bubble.close()
    image_bubble = gui["ChatImageBubble"]("res/gui/tianyi_icon.png", is_user=True, playback_manager=bubble_manager)
    _show(image_bubble)
    _capture(app, output, manifest, "bubble_image", image_bubble, "user image bubble", source)
    image_bubble.close()

    _capture_chat_states(app, output, manifest, gui, source, config, live2d_config, binder, network)
    _capture_login_states(app, output, manifest, gui, source)
    _capture_dialog_states(app, output, manifest, gui, source, network)

    window.close()
    window.deleteLater()
    app.processEvents()
    return manifest


def main() -> int:
    args = _parse_args()
    source = _source_dir(args.source)
    output = args.output.expanduser().resolve()
    manifest = render(source, output)
    manifest_payload = {
        "source": str(source),
        "output": str(output),
        "offline": True,
        "live2d_started": False,
        "network_requests": False,
        "credential_io": False,
        "llm_key_io": False,
        "audio_playback_started": False,
        "microphone_started": False,
        "coverage_inventory": ".artifacts/full-ui-style/coverage-inventory.json",
        "capture_scope": "representative QWidget client areas and Qt-standard fallbacks; not business end-to-end",
        "unverified": ["native file picker and OS window chrome", "dormant tray menu", "real Live2D/OpenGL/animations",
                       "native QMessageBox appearance", "all duplicate business-message texts",
                       "LLM loading/empty variants not separately captured"],
        "screenshots": manifest,
    }
    (output / "manifest.json").write_text(json.dumps(manifest_payload, ensure_ascii=False, indent=2), encoding="utf-8")
    print(json.dumps({"output": str(output), "screenshots": len(manifest)}, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
