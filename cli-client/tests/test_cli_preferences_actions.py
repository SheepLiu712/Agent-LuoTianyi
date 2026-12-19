import json
import threading

import pytest

from cli_client.cli.actions import ActionExecutor, ExitCode
from cli_client.session import HeadlessSession, SessionNotReadyError, SessionState


class FakeSession:
    def __init__(self):
        self.state = SessionState.READY
        self.latest = {"effective": {"address": "小林", "agreement": "音乐伙伴"}, "revision": "1"}
        self.calls = []

    def get_preferences(self):
        return self.latest

    def overwrite_preferences(self, payload):
        self.calls.append(payload)
        return dict(self.latest, source="tianyi", decisions={"proposal": "rejected"}, message="不能做恋人哦")


def _executor(session):
    executor = ActionExecutor(session_factory=lambda **kwargs: session, session_id="test")
    executor._session = session
    return executor


def test_proposal_rejection_preserves_agreement_and_snapshot():
    session = FakeSession()
    executor = _executor(session)
    record, code = executor.execute({"action": "preferences.update", "params": {"values": {"proposal": "做我的恋人"}}})
    assert code == ExitCode.SUCCESS
    assert record["data"]["decisions"] == {"proposal": "rejected"}
    assert record["data"]["preferences"]["agreement"] == "音乐伙伴"
    assert session.calls == [{"base_revision": "1", "changes": {"proposal": "做我的恋人"}}]


@pytest.mark.parametrize("values", [None, {}, {"relationship": "朋友"}, {"personality_text": "可爱"}])
def test_invalid_settings_cannot_replace_user_preferences(values):
    session = FakeSession()
    _, code = _executor(session).execute({"action": "preferences.update", "params": {"values": values}})
    assert code != ExitCode.SUCCESS and not session.calls


def test_mismatch_is_reported_without_disclosing_values():
    session = FakeSession()
    session.overwrite_preferences = lambda _: {"revision": "2", "effective": {"address": "私密称呼"}}
    record, code = _executor(session).execute(
        {"action": "preferences.update", "params": {"values": {"address": "私密称呼"}}}
    )
    assert code == ExitCode.ASSERTION_FAILED
    assert "私密称呼" not in json.dumps(record, ensure_ascii=False)


class FakeWsTransport:
    def __init__(self, *, ready=True):
        self._ready = threading.Event()
        if ready:
            self._ready.set()
        self.listener = None
        self.state_listener = None

    def set_agent_message_listener(self, listener, state_listener, system_listener=None):
        self.listener = listener
        self.state_listener = state_listener

    def wait_until_ready(self, timeout):
        return self._ready.wait(timeout)

    def is_ready(self):
        return self._ready.is_set()

    def stop(self):
        self._ready.clear()


class FakeNetworkClient:
    def __init__(self, *, ready=True):
        self.ws_transport = FakeWsTransport(ready=ready)
        self.get_calls = 0
        self.overwrite_calls = []

    def login(self, username, password, request_token=False):
        return True, "ok"

    def get_preferences(self):
        self.get_calls += 1
        return {"theme": "dark"}

    def overwrite_preferences(self, preferences):
        self.overwrite_calls.append(dict(preferences))
        return {"ok": True}


def test_facade_preferences_methods_delegate_and_require_ready():
    network = FakeNetworkClient(ready=True)
    session = HeadlessSession(base_url="http://test", network_client=network)
    session.connect("user", "pass")

    assert session.get_preferences() == {"theme": "dark"}
    session.overwrite_preferences({"theme": "light"})

    assert network.get_calls == 1
    assert network.overwrite_calls == [{"theme": "light"}]

    cold = HeadlessSession(base_url="http://test", network_client=FakeNetworkClient(ready=False))
    with pytest.raises(SessionNotReadyError):
        cold.get_preferences()
