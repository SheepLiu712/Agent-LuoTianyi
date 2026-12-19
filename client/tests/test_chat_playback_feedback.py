"""以模拟设备与 WebSocket 验证聊天回执的实际发送时机和归属。"""

import asyncio
import base64
import io
import json
import queue
import threading
import wave
from unittest.mock import Mock

import pytest

from src.message_process.message_processor import MessageProcessor
from src.message_process.multi_media_stream import MultiMediaStream, run_audio_player_worker
from src.network.ws_transport import WsTransport


class Socket:
    def __init__(self, negotiated=True):
        self.sent = []
        self.incoming = asyncio.Queue()
        self.incoming.put_nowait({"type": "system_ready"})
        offered = ["chat_playback_v1"] if negotiated else []
        self.incoming.put_nowait({"type": "auth_ok", "payload": {"capabilities": offered}})

    async def send(self, data):
        self.sent.append(json.loads(data))

    async def recv(self):
        return json.dumps(await self.incoming.get())


async def receive(transport, ws, required=True):
    transport._ws = ws
    await transport._authenticate(ws)
    received = asyncio.Queue()
    transport.set_agent_message_listener(received.put_nowait, None)
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wav:
        wav.setnchannels(1)
        wav.setsampwidth(2)
        wav.setframerate(24000)
        wav.writeframes(bytes(4800))
    audio = base64.b64encode(buf.getvalue()).decode()
    for payload in (
        {"audio": audio, "is_final_package": False},
        {"is_final_package": True, "playback_required": required},
    ):
        ws.incoming.put_nowait({"type": "agent_message", "payload": {"uuid": "a", **payload}})
    task = asyncio.create_task(transport._recv_loop(ws))
    try:
        return [await asyncio.wait_for(received.get(), 2) for _ in range(2)]
    finally:
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)


@pytest.mark.parametrize("failure", [None, "open", "write", "stop_stream"])
def test_receipt_follows_device_completion_without_user_ack(monkeypatch, failure):
    import pyaudio

    device = Mock()
    monkeypatch.setattr(pyaudio, "PyAudio", lambda: device)
    stream = device.open.return_value
    stream.get_output_latency.return_value = 0.01
    draining, release = threading.Event(), threading.Event()

    def drain():
        draining.set()
        assert release.wait(2)

    stream.stop_stream.side_effect = drain
    if failure:
        getattr(device if failure == "open" else stream, failure).side_effect = OSError("device unavailable")

    async def run():
        ws = Socket()
        transport = WsTransport("http://localhost", lambda: "user", lambda: "token")
        audio, final = await receive(transport, ws)
        processor = MessageProcessor.__new__(MessageProcessor)
        media = processor.multimedia_stream = MultiMediaStream()
        media.audio_queue_in = queue.Queue()
        media.audio_queue_out = queue.Queue()
        worker = threading.Thread(
            target=run_audio_player_worker, args=(media.audio_queue_in, media.audio_queue_out), daemon=True
        )
        worker.start()
        try:
            await asyncio.to_thread(processor.process_transport_message, audio)
            finish = asyncio.create_task(asyncio.to_thread(processor.process_transport_message, final))
            if not failure:
                assert await asyncio.to_thread(draining.wait, 2)
                assert len(ws.sent) == 1  # 仅鉴权
            release.set()
            await asyncio.wait_for(finish, 3)
            await asyncio.sleep(0)
            expected = "playback.stopped" if failure else "playback.completed"
            assert ws.sent[1:] == [{"type": expected, "payload": {"message_id": "a"}}]
        finally:
            release.set()
            media.audio_queue_in.put(None)
            worker.join(2)

    asyncio.run(run())


@pytest.mark.parametrize("case", ["legacy", "not-required", "reconnected"])
def test_no_receipt_for_unnegotiated_or_replaced_connection(case):
    async def run():
        transport = WsTransport("http://localhost", lambda: "user", lambda: "token")
        original = Socket(negotiated=case != "legacy")
        _, final = await receive(transport, original, required=case != "not-required")
        if case == "reconnected":
            transport._ws = Socket()
            await transport._authenticate(transport._ws)
        processor = MessageProcessor.__new__(MessageProcessor)
        processor.multimedia_stream = Mock()
        processor.multimedia_stream.finish_one_sentense.return_value = True
        await asyncio.to_thread(processor.process_transport_message, final)
        await asyncio.sleep(0)
        assert len(original.sent) == len(transport._ws.sent) == 1

    asyncio.run(run())
