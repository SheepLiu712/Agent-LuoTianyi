"""PR #455 N2：导出失败或取消后，桌面刷新重连按钮仍不可用。"""

import io
import json
import os
import threading
import zipfile
from unittest.mock import Mock
from urllib.parse import urlparse

import pytest
import requests
from PySide6.QtCore import QCoreApplication, QEvent
from PySide6.QtTest import QTest
from PySide6.QtWidgets import QApplication
from websockets.sync.server import serve

from src.gui import data_transfer_dialog as dialog_module
from src.gui.data_transfer_dialog import DataTransferDialog
from src.network.network_client import NetworkClient


def archive_bytes(entries=None):
    output = io.BytesIO()
    with zipfile.ZipFile(output, "w", zipfile.ZIP_DEFLATED) as archive:
        for name, content in (entries or {"manifest.json": b"{}", "data.json": b"{}"}).items():
            info = zipfile.ZipInfo(name)
            info.filename = name
            archive.writestr(info, content)
    return output.getvalue()


def response_for(request, payload, status=200):
    response = requests.Response()
    response.request = request
    response.status_code = status
    response._content = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
    response._content_consumed = True
    return response


def wait_for(predicate):
    for _ in range(500):
        if predicate():
            return
        QTest.qWait(10)
    assert predicate(), "超过测试等待预算"


@pytest.fixture(scope="module")
def qapp():
    os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
    yield QApplication.instance() or QApplication([])


@pytest.fixture
def network():
    client = NetworkClient("https://transfer.invalid")
    client.user_id = "synthetic-user"
    client.message_token = "synthetic-token"
    return client


@pytest.fixture
def export_dialog(qapp, network, tmp_path, monkeypatch):
    state = {
        "calls": [],
        "block": None,
        "started": threading.Event(),
        "release": threading.Event(),
        "status": 200,
    }

    def send(_session, request, **kwargs):
        action = urlparse(request.url).path.rsplit("/", 1)[-1]
        state["calls"].append((action, request, threading.get_ident()))
        if state["block"] == action:
            state["started"].set()
            if not state["release"].wait(5):
                raise requests.Timeout("test watchdog")
        if state["status"] != 200:
            return response_for(request, {"detail": "synthetic-error"}, state["status"])
        return response_for(request, archive_bytes())

    monkeypatch.setattr(requests.Session, "send", send)
    dialog = DataTransferDialog(network)
    dialog.tabs.setCurrentIndex(0)
    dialog.show()
    qapp.processEvents()
    yield dialog, state
    state["release"].set()
    if dialog.operation.busy:
        wait_for(lambda: not dialog.operation.busy)
    dialog.close()
    dialog.deleteLater()
    QCoreApplication.sendPostedEvents(None, QEvent.Type.DeferredDelete)
    qapp.processEvents()


def test_chat_after_saved_export_needs_no_manual_refresh(export_dialog, monkeypatch, tmp_path):
    dialog, state = export_dialog
    target = tmp_path / "export.zip"
    monkeypatch.setenv("NO_PROXY", "localhost,127.0.0.1")
    monkeypatch.setattr(dialog_module.QFileDialog, "getSaveFileName", lambda *args: (str(target), ""))
    delivered = []

    def handler(ws):
        ws.send(json.dumps({"type": "system_ready", "payload": {}}))
        assert json.loads(ws.recv())["type"] == "user_auth"
        # 导出前绑定的聊天会话已经结束，但原连接仍能收到消息并返回拒绝回执。
        bound_after_export = bool(state["calls"])
        ws.send(json.dumps({"type": "auth_ok", "payload": {}}))
        ws.send(json.dumps({"type": "chat.ready", "payload": {}}))
        for raw in ws:
            event = json.loads(raw)
            if event["type"] != "user_text":
                continue
            payload = {"ok": False, "code": "BAD_MESSAGE"}
            if bound_after_export:
                delivered.append(event["payload"]["message"])
                payload = {"ok": True}
            ws.send(json.dumps({"type": "server_ack", "reply_to": event["client_msg_id"], "payload": payload}))

    network = dialog.network_client
    network._cache = Mock()
    network._cache.local.epoch = 1
    transport = network.ws_transport
    with serve(handler, "127.0.0.1", 0) as server:
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        transport.set_base_url(f"http://127.0.0.1:{server.socket.getsockname()[1]}", verify_ssl=True)
        transport.start()
        try:
            assert transport.wait_until_ready(5)
            dialog.export_button.click()
            wait_for(lambda: not dialog.operation.busy)
            assert target.is_file()
            dialog.close_button.click()
            result = transport.submit_user_text("今天心情好吗？", ack_timeout=3)
            assert result["ok"], result
            assert delivered == ["今天心情好吗？"]
        finally:
            transport.stop()
            transport._thread.join(5)


def test_export_failure_enables_refresh_reconnect(export_dialog, monkeypatch, tmp_path):
    """场景(a)：export 失败后，refresh 按钮必须可见且可用。"""
    dialog, state = export_dialog
    assert not dialog.refresh_button.isVisible()
    target = tmp_path / "export-fail.zip"
    monkeypatch.setattr(dialog_module.QFileDialog, "getSaveFileName", lambda *args: (str(target), ""))
    state["status"] = 503
    dialog.export_button.click()
    wait_for(lambda: not dialog.operation.busy)
    assert dialog.refresh_button.isVisible()
    assert dialog.refresh_button.isEnabled()
    refreshed = []
    ui_thread = threading.get_ident()
    dialog.refresh_requested.connect(lambda: refreshed.append(threading.get_ident()))
    dialog.refresh_button.click()
    assert refreshed == [ui_thread]


@pytest.fixture
def import_dialog(qapp, network, tmp_path, monkeypatch):
    path = tmp_path / "archive.zip"
    path.write_bytes(archive_bytes())
    state = {
        "calls": [],
        "block": None,
        "started": threading.Event(),
        "release": threading.Event(),
        "status": 200,
        "commit_result": None,
        "error_detail": "synthetic-error",
        "preview_id": "preview-1",
    }

    def send(_session, request, **kwargs):
        action = urlparse(request.url).path.rsplit("/", 1)[-1]
        state["calls"].append((action, request, threading.get_ident()))
        if state["block"] == action:
            state["started"].set()
            if not state["release"].wait(5):
                raise requests.Timeout("test watchdog")
        if state["status"] != 200:
            return response_for(request, {"detail": state["error_detail"]}, state["status"])
        if action == "preview":
            payload = {
                "preview_id": state["preview_id"],
                "scope": "chat",
                "counts": {"conversations": 2, "memories": 0, "media": 0},
                "warnings": ["仅导入文字"],
            }
        elif action == "commit":
            payload = state["commit_result"] or {
                "success": True,
                "committed": True,
                "failed_phase": None,
                "imported": {"conversations": 2},
                "skipped": {},
                "backup_id": "backup-1",
                "warnings": [],
            }
        else:
            payload = archive_bytes()
        return response_for(request, payload)

    monkeypatch.setattr(requests.Session, "send", send)
    dialog = DataTransferDialog(network)
    dialog.tabs.setCurrentIndex(1)
    dialog.source_path.setText(str(path))
    dialog.show()
    qapp.processEvents()
    yield dialog, state
    state["release"].set()
    if dialog.operation.busy:
        wait_for(lambda: not dialog.operation.busy)
    dialog.close()
    dialog.deleteLater()
    QCoreApplication.sendPostedEvents(None, QEvent.Type.DeferredDelete)
    qapp.processEvents()


def test_advanced_group_collapsed_by_default(import_dialog):
    """导入页高级设置默认折叠，预览后区域默认隐藏。"""
    dialog, _state = import_dialog
    assert not dialog.advanced_group.isChecked()
    assert not dialog.advanced_content.isVisible()
    assert not dialog.post_preview_area.isVisible()
    dialog.advanced_group.setChecked(True)
    assert dialog.advanced_content.isVisible()


def test_import_preview_reachable_with_stage_based_ui(import_dialog):
    """正常预览流程：点击预览 → 预览后区域显示 → details 自动展开。"""
    dialog, state = import_dialog
    assert not dialog.post_preview_area.isVisible()
    assert not dialog.commit_button.isEnabled()
    dialog.preview_button.click()
    wait_for(lambda: not dialog.operation.busy)
    assert dialog.post_preview_area.isVisible()
    assert dialog.commit_button.isEnabled()
    assert "聊天与关联媒体" in dialog.details.toPlainText()
    assert dialog.details.isVisible()


def test_pending_index_keeps_original_preview_and_backup(import_dialog):
    dialog, state = import_dialog
    state["commit_result"] = {"success": False, "committed": True, "failed_phase": "index", "backup_id": "backup-1"}
    dialog.preview_button.click()
    wait_for(lambda: not dialog.operation.busy)
    dialog.commit_button.click()
    wait_for(lambda: not dialog.operation.busy)
    assert "数据已提交，索引恢复未完成" in dialog.status_label.text()
    assert dialog.backup_button.isEnabled()
    assert dialog.refresh_button.isEnabled()
    assert not dialog.preview_button.isEnabled()
    assert dialog.commit_button.text() == "继续恢复索引"
    state["commit_result"] = None
    dialog.commit_button.click()
    wait_for(lambda: not dialog.operation.busy)
    requests_sent = [(action, json.loads(request.body)) for action, request, _ in state["calls"] if action == "commit"]
    assert [request["preview_id"] for _, request in requests_sent] == ["preview-1", "preview-1"]
    assert dialog.status_label.text() == "导入成功。"


def test_new_preview_recovers_pending_receipt_when_window_is_reopened(import_dialog):
    dialog, state = import_dialog
    state["status"] = 409
    state["error_detail"] = {
        "code": "USER_DATA_TRANSFER_RESTORE_PENDING",
        "preview_id": "original",
        "scope": "memory",
        "committed": True,
        "failed_phase": "index",
        "backup_id": "backup-1",
    }
    dialog.preview_button.click()
    wait_for(lambda: not dialog.operation.busy)
    assert dialog.backup_button.isVisible()
    assert dialog.commit_button.text() == "继续恢复索引"
    state["status"] = 200
    dialog.commit_button.click()
    wait_for(lambda: not dialog.operation.busy)
    assert json.loads(state["calls"][-1][1].body)["preview_id"] == "original"


@pytest.mark.parametrize("backup_id", ["other-backup", None])
def test_commit_conflict_switches_to_other_devices_pending_preview(import_dialog, backup_id):
    dialog, state = import_dialog
    state["preview_id"] = "completed-preview"
    dialog.preview_button.click()
    wait_for(lambda: not dialog.operation.busy)
    dialog.commit_button.click()
    wait_for(lambda: not dialog.operation.busy)
    assert dialog.backup_button.isEnabled() and dialog._backup_id == "backup-1"
    state["preview_id"] = "preview-1"
    dialog.preview_button.click()
    wait_for(lambda: not dialog.operation.busy)
    state["status"] = 409
    state["error_detail"] = {
        "code": "USER_DATA_TRANSFER_RESTORE_PENDING",
        "preview_id": "other-device",
        "scope": "memory",
        "committed": True,
        "failed_phase": "index",
        "backup_id": backup_id,
    }
    dialog.commit_button.click()
    wait_for(lambda: not dialog.operation.busy)
    assert json.loads(state["calls"][-1][1].body)["preview_id"] == "preview-1"
    assert dialog.backup_button.isEnabled() == bool(backup_id)
    assert dialog._backup_id == (backup_id or "")
    assert dialog._preview["scope"] == "memory"
    state["status"] = 200
    dialog.commit_button.click()
    wait_for(lambda: not dialog.operation.busy)
    assert json.loads(state["calls"][-1][1].body)["preview_id"] == "other-device"
    assert dialog.status_label.text() == "导入成功。"


def test_export_cancel_enables_refresh_reconnect(export_dialog, monkeypatch, tmp_path):
    """场景(b)：export 取消并 settled 后，refresh 按钮必须可见且可用。"""
    dialog, state = export_dialog
    assert not dialog.refresh_button.isVisible()
    target = tmp_path / "export-cancel.zip"
    monkeypatch.setattr(dialog_module.QFileDialog, "getSaveFileName", lambda *args: (str(target), ""))
    state["block"] = "export"
    dialog.export_button.click()
    wait_for(state["started"].is_set)
    assert dialog.cancel_button.isVisible()
    assert dialog.cancel_button.isEnabled()
    dialog.cancel_button.click()
    assert dialog._cancelled
    state["release"].set()
    wait_for(lambda: not dialog.operation.busy)
    assert dialog.refresh_button.isVisible()
    assert dialog.refresh_button.isEnabled()
    refreshed = []
    ui_thread = threading.get_ident()
    dialog.refresh_requested.connect(lambda: refreshed.append(threading.get_ident()))
    dialog.refresh_button.click()
    assert refreshed == [ui_thread]


@pytest.mark.parametrize("warnings", [[], ["旧媒体缺失"]])
def test_import_result_is_concise_and_usage_preserves_receipt(import_dialog, warnings, monkeypatch):
    dialog, state = import_dialog
    state["commit_result"] = {
        "success": True,
        "committed": True,
        "imported": {"conversations": 2},
        "skipped": {},
        "warnings": warnings,
    }
    dialog.preview_button.click()
    wait_for(lambda: not dialog.operation.busy)
    dialog.commit_button.click()
    wait_for(lambda: not dialog.operation.busy)
    assert dialog.details.isVisible() == bool(warnings)
    assert dialog.status_label.text() == ("导入完成，请查看以下提示。" if warnings else "导入成功。")
    notices = []
    monkeypatch.setattr(dialog, "_show_information", lambda title, text: notices.append((title, text)))
    dialog.usage_button.click()
    assert notices[0][0] == "使用须知"
    assert "1 GiB" in notices[0][1]
    assert "记录 2" in notices[0][1]
