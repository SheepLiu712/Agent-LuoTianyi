"""无界面客户端在实时回复中只缓存音频，不自动播放。"""

import asyncio
import json
from contextlib import asynccontextmanager
from unittest.mock import AsyncMock

from cli_client.network.ws_transport import WsTransport


def exercise(monkeypatch, connections):
    transport = WsTransport("http://localhost", lambda: "user", lambda: "token")
    received = []
    transport.set_agent_message_listener(received.append, None)
    outgoing = []

    @asynccontextmanager
    async def connect(*args, **kwargs):
        capabilities, messages = connections[len(outgoing)]
        events = iter(
            [
                {"type": "system_ready"},
                {"type": "auth_ok", "payload": {"capabilities": capabilities}},
                *[{"type": "agent_message", "payload": message} for message in messages],
            ]
        )
        sent = []
        outgoing.append(sent)

        async def receive():
            event = next(events, None)
            if event is None:
                transport._stop_event.set()
                return '{"type":"hb_pong"}'
            return json.dumps(event)

        yield AsyncMock(recv=receive, send=AsyncMock(side_effect=lambda raw: sent.append(json.loads(raw))))

    monkeypatch.setattr("cli_client.network.ws_transport.websockets.connect", connect)
    for _ in connections:
        transport._stop_event.clear()
        asyncio.run(asyncio.wait_for(transport._run(), 2))
    assert len(received) == sum(len(messages) for _, messages in connections)
    for sent in outgoing:
        auth = next(event for event in sent if event["type"] == "user_auth")
        assert "chat_playback_v1" in auth["payload"]["capabilities"]
    return [[event for event in sent if event["type"].startswith("playback.")] for sent in outgoing]


def test_cli_skips_only_successful_audio_when_requested(monkeypatch):
    final = {"uuid": "song", "is_final_package": True, "playback_required": True}
    messages = [
        {**final, "is_final_package": False, "audio": "d2F2"},
        final,
        final,
        {**final, "uuid": "text", "text": "文字"},
        {**final, "uuid": "failed", "audio": "d2F2", "audio_error": True},
        {"uuid": "unrequested", "audio": "d2F2", "is_final_package": True},
        {**final, "uuid": "speech", "audio": "d2F2"},
    ]
    assert exercise(monkeypatch, [(["chat_playback_v1"], messages)]) == [
        [
            {"type": "playback.skipped", "payload": {"message_id": "song"}},
            {"type": "playback.skipped", "payload": {"message_id": "speech"}},
        ]
    ]


def test_cli_reconnect_does_not_inherit_audio_or_negotiation(monkeypatch):
    final = {"uuid": "song", "is_final_package": True, "playback_required": True}
    connections = [
        (["chat_playback_v1"], [{"uuid": "song", "is_final_package": False, "audio": "d2F2"}]),
        (["chat_playback_v1"], [final]),
        (["negative_ack_v1"], [{**final, "audio": "d2F2"}]),
    ]
    assert exercise(monkeypatch, connections) == [[], [], []]
