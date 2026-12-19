import time
from unittest.mock import Mock
import pytest
import requests
from PySide6.QtWidgets import QApplication

from src.gui.preferences_dialog import PreferencesDialog
from src.network.network_client import NetworkClient


@pytest.fixture
def network():
    network = NetworkClient("http://127.0.0.1:9")
    network.user_id, network.message_token = "test-user", "test-token"
    network.session = Mock()
    return network


def wait(dialog):
    deadline = time.monotonic() + 3
    while dialog.timer.isActive() and time.monotonic() < deadline:
        QApplication.processEvents()
    assert not dialog.timer.isActive()


def response(**data):
    return Mock(status_code=200, json=lambda: data)


@pytest.mark.parametrize(
    "failure",
    [Mock(status_code=401), Mock(status_code=503), requests.Timeout(), requests.ConnectionError(), response()],
)
def test_failure_blocks_write_and_retry_recovers(network, failure):
    app = QApplication.instance() or QApplication([])
    network.session.post.side_effect = [failure, response(revision="0", effective={})]
    dialog = PreferencesDialog(network)
    wait(dialog)
    assert not dialog.save_btn.isEnabled() and not dialog.retry_btn.isHidden()
    dialog.retry_btn.click()
    wait(dialog)
    dialog.inputs["address"].setText("小林")
    assert dialog.save_btn.isEnabled()
    assert all(c.args[0].endswith("/v2/get") for c in network.session.post.call_args_list)
    dialog.close()
    app.processEvents()


def test_lost_response_partial_acceptance_and_clear(network):
    app = QApplication.instance() or QApplication([])
    network.session.post.side_effect = [
        response(revision="0", effective={"agreement": "音乐伙伴"}),
        requests.Timeout(),
        response(
            source="tianyi",
            revision="1",
            effective={"address": "小林", "agreement": "音乐伙伴"},
            decisions={"address": "accepted", "proposal": "rejected"},
            agreement_change="unchanged",
            message="小林，恋人不行哦。",
        ),
        response(source="system", code="CLEARED", message="已解除", revision="2", effective={"address": "小林"}),
    ]
    d = PreferencesDialog(network)
    wait(d)
    d.inputs["address"].setText("小林")
    d.inputs["proposal"].setText("做我的恋人")
    d.save_btn.click()
    wait(d)
    assert not d.avatar.isHidden() and "小林" in d.bubble.text()
    assert "音乐伙伴" in d.status["proposal"].text() and d.inputs["proposal"].text() == "做我的恋人"
    calls = network.session.post.call_args_list
    assert calls[2].args[0].endswith("/v2/result")
    assert calls[1].kwargs["json"]["request_id"] == calls[2].kwargs["json"]["request_id"]
    d.inputs["wish"].setText("像朋友一样聊")
    assert d.changes() == {"wish": "像朋友一样聊"}
    d.clear_buttons["proposal"].click()
    wait(d)
    assert d.inputs["proposal"].text() == "做我的恋人"
    assert d.avatar.isHidden() and "已解除" in d.system.text()
    assert d.changes() == {"wish": "像朋友一样聊"}
    d.close()
    app.processEvents()
