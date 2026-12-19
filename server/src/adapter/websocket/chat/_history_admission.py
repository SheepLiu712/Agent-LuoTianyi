"""把完整聊天输入接纳为可同步历史，保持传输标识与正式身份分离。"""

import asyncio
from dataclasses import replace
from datetime import datetime

import src.domain.agent as d
from src.domain.conversation_type import ConversationItem


async def accept_input(history, binding, event, stimulus):
    kind, content, metadata = "text", "", {}
    message_uuid = ""
    if isinstance(stimulus, d.TextMessage):
        content = stimulus.text
    elif isinstance(stimulus, d.ImageMessage):
        kind = "image"
        metadata = {"media_id": stimulus.media_ref.media_id}
    elif isinstance(stimulus, d.VoiceMessage):
        kind = "audio"
        message_uuid = stimulus.message_uuid
        metadata = {"media_id": stimulus.media_ref.media_id, "duration_ms": stimulus.duration_ms}
    else:
        raise TypeError("只有完整聊天消息可以进入持久接纳入口")
    item = ConversationItem(message_uuid, datetime.now().isoformat(), "user", kind, content, metadata)
    request_id = stimulus.client_msg_id
    if isinstance(stimulus, d.VoiceMessage):
        request_id = event.payload["upload_id"]
    receipt = await asyncio.to_thread(
        history.accept,
        binding.user_uuid,
        binding.stage.character_id,
        request_id,
        item,
        expected_epoch=event.payload.get("history_epoch"),
    )
    return replace(stimulus, message_uuid=receipt.message_uuid, history_epoch=receipt.history_epoch), receipt
