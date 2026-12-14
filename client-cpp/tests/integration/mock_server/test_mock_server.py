import asyncio, base64, json, struct, unittest, zipfile
from io import BytesIO
from aiohttp import ClientSession
from aiohttp.test_utils import AioHTTPTestCase
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "fixtures" / "mock_server"))
from mock_agentluo_server import STATE, create_app


class MockProtocolTest(AioHTTPTestCase):
    async def get_application(self):
        return create_app()

    async def asyncSetUp(self):
        await super().asyncSetUp()
        STATE.users.clear(); STATE.history.clear(); STATE.require_agreement = False
        STATE.dynamics.clear(); STATE.comments.clear(); STATE.read_at.clear(); STATE.media.clear(); STATE.requests.clear()
        STATE.register_decrypt_failures = 0; STATE.history_delay = 0.0
        STATE.chat_receipts.clear(); STATE.voice_uploads.clear(); STATE.voice_completed = 0
        STATE.chat_nacks = 0; STATE.chat_drop_acks = 0; STATE.chat_nack_retryable = True
        STATE.chat_duplicate_packets = False; STATE.chat_stream_audio = False
        STATE.chat_auth_errors = 0; STATE.chat_pings = 0; STATE.chat_typing = 0
        STATE.calls.clear(); STATE.call_clients.clear()
        STATE.call_hold_audio = False; STATE.call_drop_ended = False
        STATE.call_drop_audio_frames = 0
        STATE.chat_clients.clear(); STATE.preferences.clear(); STATE.avatars.clear()
        STATE.previews.clear(); STATE.backups.clear(); STATE.memories.clear()
        STATE.avatar_sync_rejections = 0; STATE.avatar_sync_rejection_status = 401; STATE.avatar_304 = 0; STATE.reset_busy = False; STATE.commit_fail = False
        STATE.llm_responses.clear(); STATE.llm_requests.clear(); STATE.llm_modes.clear()
        STATE.llm_cancel_after_delta = False; STATE.openai_delay = 0.01; STATE.openai_status = 200
        STATE.openai_active = 0; STATE.openai_cancelled = 0
        public = STATE.private_key.public_key()
        encrypted = public.encrypt(b"password", padding.OAEP(mgf=padding.MGF1(hashes.SHA256()), algorithm=hashes.SHA256(), label=None))
        async with self.client.post("/auth/register", json={"username": "alice", "password": base64.b64encode(encrypted).decode(), "invite_code": "INVITE"}) as response:
            self.assertEqual(response.status, 200)
        async with self.client.post("/auth/login", json={"username": "alice", "password": base64.b64encode(encrypted).decode()}) as response:
            self.tokens = await response.json()
        self.headers = {"Authorization": "Bearer " + self.tokens["message_token"]}

    async def test_http_history_epoch_and_rotation(self):
        async with self.client.get("/history/state?character_id=luotianyi", headers=self.headers) as response:
            self.assertEqual(response.status, 200); state = await response.json()
        async with self.client.get("/history?protocol_version=2&character_id=luotianyi&history_epoch=" + state["history_epoch"] + "&through_index=0", headers=self.headers) as response:
            self.assertEqual(response.status, 200); self.assertEqual((await response.json())["covered_range"], {"after_index": 0, "through_index": 0})
        async with self.client.post("/__mock/trigger_epoch_reset") as response: self.assertEqual(response.status, 200)
        async with self.client.get("/history?protocol_version=2&character_id=luotianyi&history_epoch=" + state["history_epoch"] + "&through_index=0", headers=self.headers) as response:
            self.assertEqual(response.status, 409); self.assertEqual((await response.json())["detail"]["code"], "HISTORY_EPOCH_MISMATCH")
        async with self.client.post("/auth/auto_login", json={"username": "alice", "token": self.tokens["login_token"]}) as response:
            self.assertEqual(response.status, 200); rotated = await response.json()
        async with self.client.get("/history/state?character_id=luotianyi", headers=self.headers) as response: self.assertEqual(response.status, 401)
        self.headers["Authorization"] = "Bearer " + rotated["message_token"]

    async def test_chat_and_call_wire(self):
        async with ClientSession() as session:
            async with session.ws_connect(str(self.server.make_url("/chat_ws"))) as ws:
                self.assertEqual((await ws.receive_json())["type"], "system_ready")
                await ws.send_json({"type": "user_auth", "client_msg_id": "a", "payload": {"username": "alice", "token": self.tokens["message_token"], "capabilities": ["negative_ack_v1"]}})
                self.assertEqual((await ws.receive_json())["type"], "auth_ok"); self.assertEqual((await ws.receive_json())["type"], "chat.ready")
                await ws.send_json({"type": "user_text", "client_msg_id": "m1", "payload": {"message": "hello"}})
                self.assertEqual((await ws.receive_json())["type"], "server_ack"); self.assertEqual((await ws.receive_json())["type"], "message.committed")
                packet = await ws.receive_json(); self.assertEqual(packet["type"], "agent_message"); self.assertTrue(base64.b64decode(packet["payload"]["audio"]).startswith(b"RIFF"))
                self.assertTrue((await ws.receive_json())["payload"]["is_final_package"])
            async with session.ws_connect(str(self.server.make_url("/call_ws"))) as ws:
                self.assertEqual((await ws.receive_json())["type"], "system_ready")
                await ws.send_json({"type": "user_auth", "client_msg_id": "call-auth", "payload": {"username": "alice", "token": self.tokens["message_token"]}})
                self.assertEqual((await ws.receive_json())["type"], "auth_ok")
                await ws.send_json({"protocol": "call.v1", "type": "call.start", "seq": 1, "client_request_id": "request-1", "character_id": "luotianyi", "audio": {"encoding": "pcm_s16le", "sample_rate": 16000, "channels": 1}})
                state = await ws.receive_json(); self.assertEqual((state["type"], state["seq"]), ("call.state", 1)); call_id = state["call_id"]
                self.assertEqual((await ws.receive_json())["type"], "ack")
                self.assertEqual((await ws.receive_json())["type"], "call.active")
                stream = await ws.receive_json(); self.assertEqual((stream["type"], stream["seq"], stream["sample_rate"]), ("audio.stream_started", 3, 24000))
                audio = await ws.receive()
                self.assertEqual(audio.type.name, "BINARY"); self.assertEqual(len(audio.data[:15]), 15)
                self.assertEqual(audio.data[0], 1); self.assertEqual(audio.data[1], 2); self.assertEqual(audio.data[7:11], b"\x00\x00\x00\x04")
                mic = b"\x10\x00" * 320
                await ws.send_bytes(struct.pack(">BBBIII", 1, 2, 0, 0, 2, len(mic)) + mic)
                self.assertEqual((await ws.receive_json())["ack_seq"], 2)
                await ws.send_json({"protocol": "call.v1", "type": "playback.completed", "seq": 3, "call_id": call_id, "stream_id": 1, "response_id": stream["response_id"]})
                self.assertEqual((await ws.receive_json())["ack_seq"], 3)
                async with session.post(str(self.server.make_url("/__mock/trigger_call_interrupt"))) as response: self.assertEqual(response.status, 200)
                stop = await ws.receive_json(); self.assertEqual(stop["type"], "playback.stop"); self.assertEqual(stop["retire_server_seq"], {"from": 3, "through": 4})
                await ws.send_json({"protocol": "call.v1", "type": "playback.stopped", "seq": 4, "call_id": call_id, "response_id": stop["response_id"], "stop_seq": stop["seq"]})
                self.assertEqual((await ws.receive_json())["type"], "ack")
                async with session.get(str(self.server.make_url("/__mock/health"))) as response:
                    health = await response.json(); self.assertEqual(health["call_audio_frames"], 1); self.assertEqual(health["call_audio_bytes"], 640)
                    self.assertEqual(health["playback_stopped"], 1); self.assertEqual(health["playback_completed"], 1)
                    self.assertEqual(health["calls"][call_id]["stopped"][0]["stop_seq"], stop["seq"])
                await ws.send_json({"protocol": "call.v1", "type": "call.hangup", "seq": 5, "call_id": call_id, "reason": "user_hangup"})
                ended = await ws.receive_json(); self.assertEqual((ended["type"], ended["outcome"], ended["end_reason"]), ("call.ended", "connected", "user_hangup"))
                self.assertEqual(ended["seq"], stop["seq"] + 1)

    async def test_agreement_gate_dynamics_and_capability(self):
        async with self.client.post("/__mock/require_agreement", json={"required": True}) as response: self.assertEqual(response.status, 200)
        encrypted = base64.b64encode(STATE.private_key.public_key().encrypt(b"password", padding.OAEP(mgf=padding.MGF1(hashes.SHA256()), algorithm=hashes.SHA256(), label=None))).decode()
        async with self.client.post("/auth/login", json={"username": "alice", "password": encrypted}) as response:
            self.assertEqual(response.status, 403); self.assertEqual((await response.json())["code"], "AGREEMENT_REQUIRED")
        async with self.client.get("/auth/agreement") as response:
            agreement = await response.json(); self.assertEqual(agreement["format"], "agreement.richtext.v1")
        async with self.client.post("/auth/agreement/accept", json={"agreement_version": agreement["version"], "accepted": True, "credential": {"kind": "password", "username": "alice", "password": encrypted}}) as response: self.assertEqual(response.status, 200)
        async with self.client.post("/__mock/require_agreement", json={"required": False}) as response: self.assertEqual(response.status, 200)
        async with self.client.post("/dynamics", json={"username": "alice", "token": self.tokens["login_token"], "content": "rejected"}) as response: self.assertEqual(response.status, 401)
        async with self.client.post("/dynamics", json={"username": "alice", "token": self.tokens["message_token"], "content": "hello"}) as response:
            self.assertEqual(response.status, 200); dynamic_id = (await response.json())["item"]["id"]
        async with self.client.get("/dynamics/" + dynamic_id + "/comments?username=alice", headers=self.headers) as response: self.assertEqual((await response.json())["items"], [])
        async with self.client.post("/dynamics/" + dynamic_id + "/comments", json={"username": "alice", "token": self.tokens["login_token"], "content": "rejected"}) as response: self.assertEqual(response.status, 401)
        async with self.client.post("/dynamics/" + dynamic_id + "/comments", json={"username": "alice", "token": self.tokens["message_token"], "content": "nice"}) as response: self.assertEqual(response.status, 200)
        async with self.client.post("/dynamics/read", json={"username": "alice", "token": self.tokens["login_token"]}) as response: self.assertEqual(response.status, 401)
        async with self.client.post("/dynamics/read", json={"username": "alice", "token": self.tokens["message_token"]}) as response: self.assertEqual(response.status, 200)
        async with self.client.get("/call/capability?character_id=luotianyi", headers=self.headers) as response: self.assertEqual((await response.json())["reason"], "available")

    async def test_sparse_seed_media_pagination_unread_and_counters(self):
        async with self.client.post("/__mock/seed_history", json={"username": "alice", "count": 6, "sparse": True}) as response:
            seeded = await response.json(); self.assertEqual(seeded["latest_index"], 12)
        epoch = seeded["history_epoch"]
        async with self.client.get("/history", params={"protocol_version": "2", "character_id": "luotianyi", "history_epoch": epoch, "after_index": 0, "through_index": 12, "limit": 2, "direction": "desc"}, headers=self.headers) as response:
            page = await response.json(); self.assertEqual([x["index"] for x in page["items"]], [10, 12]); self.assertEqual(page["covered_range"], {"after_index": 9, "through_index": 12})
        async with self.client.post("/__mock/seed_media", json={"uuid": "remote", "data": "AAECAw==", "mime": "audio/wav"}) as response: self.assertEqual(response.status, 200)
        async with self.client.post("/media/status", headers=self.headers, json={"character_id": "luotianyi", "history_epoch": epoch, "items": [{"message_uuid": "remote", "purpose": "user_audio"}]}) as response:
            self.assertTrue((await response.json())["items"][0]["available"])
        async with self.client.get("/media/messages/remote/user_audio", params={"character_id": "luotianyi", "history_epoch": epoch}, headers=self.headers) as response: self.assertEqual(await response.read(), b"\0\1\2\3")
        token = {"username": "alice", "token": self.tokens["message_token"]}
        posts = []
        for i in range(3):
            async with self.client.post("/dynamics", json={**token, "content": str(i)}) as response: posts.append((await response.json())["item"])
        async with self.client.get("/dynamics?limit=2", headers=self.headers) as response:
            page = await response.json(); self.assertEqual([x["id"] for x in page["items"]], [posts[2]["id"], posts[1]["id"]]); self.assertTrue(page["has_more"])
        async with self.client.get("/dynamics", params={"limit": 2, "cursor": page["next_cursor"]}, headers=self.headers) as response:
            page = await response.json(); self.assertEqual(page["items"][0]["id"], posts[0]["id"]); self.assertFalse(page["has_more"])
        path = "/dynamics/" + posts[0]["id"] + "/comments"
        async with self.client.post(path, json={**token, "content": "parent"}) as response: parent = (await response.json())["item"]["id"]
        async with self.client.post(path, json={**token, "content": "reply", "parent_comment_id": parent}) as response: self.assertEqual((await response.json())["item"]["parent_comment_id"], parent)
        async with self.client.get(path + "?limit=1", headers=self.headers) as response: self.assertTrue((await response.json())["has_more"])
        async with self.client.get("/dynamics/unread", headers=self.headers) as response: self.assertTrue((await response.json())["has_unread"])
        async with self.client.post("/dynamics/read", json=token) as response: self.assertEqual(response.status, 200)
        async with self.client.get("/dynamics/unread", headers=self.headers) as response: self.assertFalse((await response.json())["has_unread"])
        async with self.client.get("/__mock/health") as response: self.assertEqual((await response.json())["requests"]["/history"], 1)


    async def test_stream_dedup_voice_commit_and_negative_ack(self):
        async with self.client.ws_connect("/chat_ws") as ws:
            self.assertEqual((await ws.receive_json())["type"], "system_ready")
            await ws.send_json({"type": "user_auth", "payload": {"username": "alice", "token": self.tokens["message_token"], "capabilities": ["negative_ack_v1"]}})
            self.assertEqual((await ws.receive_json())["type"], "auth_ok")
            self.assertEqual((await ws.receive_json())["type"], "chat.ready")
            STATE.chat_stream_audio = True; STATE.chat_duplicate_packets = True
            request = {"type": "user_text", "client_msg_id": "stream-text", "payload": {"text": "stream"}}
            await ws.send_json(request)
            ack = await ws.receive_json(); self.assertTrue(ack["payload"]["ok"])
            self.assertEqual((await ws.receive_json())["type"], "message.committed")
            first = await ws.receive_json(); self.assertEqual(await ws.receive_json(), first)
            wav = base64.b64decode(first["payload"]["audio"])
            self.assertEqual(wav[:4], b"RIFF"); self.assertEqual(struct.unpack_from("<I", wav, 4)[0], 0xFFFFFFFF)
            tail = await ws.receive_json(); self.assertEqual(tail["payload"]["packet_sequence"], 1)
            self.assertTrue(base64.b64decode(tail["payload"]["audio"]))
            self.assertTrue((await ws.receive_json())["payload"]["is_final_package"])
            self.assertEqual((await ws.receive_json())["payload"]["item"]["source"], "assistant")
            await ws.send_json(request); self.assertEqual(await ws.receive_json(), ack)
            self.assertEqual(len(STATE.history_state(STATE.user("alice"), "luotianyi")["items"]), 2)
            STATE.chat_nacks = 1; STATE.chat_nack_retryable = False
            await ws.send_json({**request, "client_msg_id": "reject"})
            nack = (await ws.receive_json())["payload"]; self.assertFalse(nack["ok"]); self.assertFalse(nack["retryable"])

            async def voice(request_id, payload):
                await ws.send_json({"type": "user_voice", "client_msg_id": request_id, "payload": {"upload_id": "voice-upload", **payload}})
                value = await ws.receive_json(); self.assertEqual(value["reply_to"], request_id); return value["payload"]
            # Protocol fixture only: actual FFmpeg M4A is checked by the native C++ integration test.
            media = b"\x00\x00\x00\x18ftypM4A " + bytes(50000) + b"\x00\x00\x00\x08moov"
            self.assertTrue((await voice("begin", {"phase": "begin", "mime_type": "audio/mp4", "container": "m4a", "codec": "aac_lc", "byte_length": len(media), "total_chunks": 2, "duration_ms": 1000}))["ok"])
            missing = await voice("early-finalize", {"phase": "finalize"}); self.assertFalse(missing["ok"]); self.assertTrue(missing["retryable"])
            for index, chunk in enumerate((media[:49152], media[49152:])):
                self.assertTrue((await voice(f"chunk-{index}", {"phase": "chunk", "chunk_index": index, "audio_base64": base64.b64encode(chunk).decode()}))["ok"])
            receipt = await voice("finalize", {"phase": "finalize"}); self.assertTrue(receipt["ok"]); self.assertIn("message_uuid", receipt)
            committed = await ws.receive_json(); self.assertEqual(committed["type"], "message.committed"); self.assertEqual(committed["payload"]["item"]["uuid"], receipt["message_uuid"])
            self.assertEqual(STATE.media[receipt["message_uuid"]]["data"], media)
            self.assertEqual(await voice("finalize", {"phase": "finalize"}), receipt)
            self.assertEqual(STATE.voice_completed, 1)


    async def test_preferences_avatars_and_data_transfer(self):
        token = {"username": "alice", "token": self.tokens["message_token"]}
        async with self.client.post("/preference/get", json={**token, "token": self.tokens["login_token"]}) as response: self.assertEqual(response.status, 401)
        async with self.client.post("/preference/overwrite", json={**token, "preferences": {"relationship": 5}}) as response: self.assertEqual(response.status, 422)
        values = {"relationship": "friend", "#sym:personality_text": "curious", "custom_context": ["one"]}
        async with self.client.post("/preference/overwrite", json={**token, "preferences": values}) as response: self.assertEqual(response.status, 200)
        async with self.client.post("/preference/get", json=token) as response: self.assertEqual((await response.json())["preferences"], values)
        async with self.client.get("/avatars?username=alice", headers=self.headers) as response:
            avatar = await response.json(); etag = response.headers["ETag"]
        sync_headers = {"Authorization": "Bearer " + avatar["sync_token"], "If-None-Match": etag}
        async with self.client.get("/avatars?username=alice", headers=sync_headers) as response: self.assertEqual(response.status, 304); self.assertEqual(await response.read(), b"")
        STATE.avatar_sync_rejections = 1
        async with self.client.get("/avatars?username=alice", headers=sync_headers) as response: self.assertEqual(response.status, 401)
        async with self.client.get("/avatars?username=alice", headers={**self.headers, "If-None-Match": etag}) as response: self.assertEqual(response.status, 304); self.assertNotEqual(response.headers["X-Avatar-Token"], avatar["sync_token"])
        async with self.client.put("/avatars/user?username=alice", headers=self.headers, json={"data_uri": None}) as response: self.assertEqual(response.status, 422)
        async with self.client.put("/avatars/user?username=alice", headers=self.headers, json={"image": "data:image/png;base64,aGVsbG8="}) as response: self.assertIsNotNone((await response.json())["user"])
        async with self.client.put("/avatars/user?username=alice", headers=self.headers, json={"image": None}) as response: self.assertIsNone((await response.json())["user"])
        data = json.dumps([{"role": "user", "content": "one"}, {"role": "assistant", "content": "two"}]).encode()
        path = "/user/data/import/preview?source_format=generic&scope=chat&character_id=luotianyi"
        async with self.client.post(path, data=data, headers={**self.headers, "Content-Type": "application/octet-stream"}) as response:
            self.assertEqual(response.status, 200); preview = await response.json(); self.assertEqual(preview["counts"]["conversations"], 2)
        commit = {"preview_id": preview["preview_id"], "mode": "replace", "confirm_replace": True, "extract_memories": True}
        async with self.client.post("/user/data/import/commit", json={**commit, "confirm_replace": False}, headers=self.headers) as response: self.assertEqual(response.status, 422)
        STATE.commit_fail = True
        async with self.client.post("/user/data/import/commit", json=commit, headers=self.headers) as response: self.assertEqual(response.status, 200); self.assertFalse((await response.json())["committed"])
        STATE.commit_fail = False
        async with self.client.post("/user/data/import/commit", json=commit, headers=self.headers) as response:
            receipt = await response.json(); self.assertTrue(receipt["success"]); self.assertTrue(receipt["committed"])
        async with self.client.post("/user/data/import/commit", json=commit, headers=self.headers) as response: self.assertEqual(await response.json(), receipt)
        async with self.client.get("/user/data/backups/" + receipt["backup_id"], headers=self.headers) as response: self.assertTrue(zipfile.is_zipfile(BytesIO(await response.read())))
        async with self.client.get("/user/data/export?scope=all&format=zip", headers=self.headers) as response:
            archive = await response.read(); self.assertEqual(response.status, 200)
            with zipfile.ZipFile(BytesIO(archive)) as stream: self.assertEqual(len(json.loads(stream.read("data.json"))["conversations"]), 2)
        async with self.client.post("/user/data/import/preview?source_format=native&scope=all", data=archive, headers={**self.headers, "Content-Type": "application/octet-stream"}) as response: self.assertEqual((await response.json())["source_format"], "native")
        STATE.reset_busy = True
        async with self.client.post("/user/data/reset", json={"username": "alice"}, headers=self.headers) as response: self.assertEqual(response.status, 409)
        STATE.reset_busy = False
        async with self.client.post("/user/data/reset", json={"username": "alice"}, headers=self.headers) as response: self.assertTrue((await response.json())["ok"])
        self.assertFalse(STATE.history_state(STATE.user("alice"), "luotianyi")["items"])

    async def test_llm_sse_wire_sequence_and_cancel(self):
        async with self.client.get("/llm/client-model-types", headers=self.headers) as response: self.assertEqual((await response.json())["types"][0]["id"], "chat")
        body = {"model": "mock", "messages": [{"role": "user", "content": "hello"}], "stream": True}
        provider_headers = {"Authorization": "Bearer mock-key"}
        async with self.client.post("/mock_openai/v1/chat/completions", json=body, headers=provider_headers) as response:
            self.assertEqual(response.content_type, "text/event-stream"); sse = await response.text(); self.assertIn("data: [DONE]", sse); self.assertIn("offline ", sse)
        async with self.client.post("/mock_openai/v1/chat/completions", json={**body, "stream": False}, headers=provider_headers) as response: self.assertEqual((await response.json())["choices"][0]["message"]["content"], "offline mock reply")
        STATE.openai_delay = 0.1
        async with self.client.post("/mock_openai/v1/chat/completions", json=body, headers=provider_headers) as response:
            await response.content.readany(); response.close()
        for _ in range(100):
            if STATE.openai_active == 0: break
            await asyncio.sleep(0.01)
        self.assertEqual(STATE.openai_active, 0); self.assertGreaterEqual(STATE.openai_cancelled, 1)
        async with self.client.ws_connect("/chat_ws") as ws:
            await ws.receive_json(); await ws.send_json({"type": "user_auth", "payload": {"token": self.tokens["message_token"]}})
            await ws.receive_json(); await ws.receive_json()
            async def delegate(client_id):
                await ws.send_json({"type": "user_text", "client_msg_id": client_id, "payload": {"text": "delegate", "llm_mode": {"types": ["chat"], "stream": True}}})
                self.assertEqual((await ws.receive_json())["type"], "server_ack"); await ws.receive_json()
                request = await ws.receive_json(); self.assertEqual(request["type"], "llm_request"); self.assertEqual(request["payload"]["type"], "chat"); return request["payload"]["request_id"]
            request_id = await delegate("success")
            await ws.send_json({"type": "llm_response", "payload": {"request_id": request_id, "sequence": 0, "delta": "reply", "done": False}})
            await ws.send_json({"type": "llm_response", "payload": {"request_id": request_id, "sequence": 1, "content": "reply", "done": True}})
            self.assertEqual((await ws.receive_json())["type"], "agent_message"); self.assertEqual((await ws.receive_json())["type"], "message.committed")
            STATE.llm_cancel_after_delta = True; request_id = await delegate("cancel")
            await ws.send_json({"type": "llm_response", "payload": {"request_id": request_id, "sequence": 0, "delta": "first", "done": False}})
            cancel = await ws.receive_json(); self.assertEqual(cancel["type"], "llm_cancel"); self.assertEqual(cancel["payload"]["request_id"], request_id)
            await ws.send_json({"type": "llm_response", "payload": {"request_id": request_id, "error": "CANCELLED", "done": True}})
            await ws.send_json({"type": "hb_ping", "payload": {"ping_id": 1}}); await ws.receive_json()
            self.assertEqual(STATE.llm_requests[request_id]["error"], "CANCELLED")


if __name__ == "__main__": unittest.main()
