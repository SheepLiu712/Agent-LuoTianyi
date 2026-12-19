"""历史同步及按消息身份访问媒体的鉴权 HTTP 边界。"""

import asyncio
from typing import Literal

from fastapi import Depends, Header, HTTPException
from fastapi.responses import FileResponse
from pydantic import BaseModel, Field

from src.application.user.history_query import HistoryQueryService
from src.infrastructure.persistence.chat_history import HistoryEpochMismatch, InvalidHistoryQuery
from src.web.http.runtime_access import require_bearer_token


class MediaIdentity(BaseModel):
    message_uuid: str = Field(min_length=1, max_length=128)
    purpose: Literal["image", "user_audio", "assistant_tts"]


class MediaStatusRequest(BaseModel):
    character_id: str = Field(min_length=1, max_length=64)
    history_epoch: str = Field(min_length=1, max_length=128)
    items: list[MediaIdentity] = Field(min_length=1, max_length=200)


async def authenticated_user(runtime, token):
    owner = await asyncio.to_thread(runtime.database_manager.credential_service.authenticate_message_token, token)
    if owner is None:
        raise HTTPException(status_code=401, detail="消息令牌无效或已过期")
    return owner


def queries(runtime):
    return HistoryQueryService(
        runtime.database_manager.conversation_service.history, runtime.user_interface.media_resolver
    )


async def invoke(operation, *args, **kwargs):
    try:
        return await asyncio.to_thread(operation, *args, **kwargs)
    except HistoryEpochMismatch as error:
        raise HTTPException(status_code=409, detail={"code": "HISTORY_EPOCH_MISMATCH"}) from error
    except InvalidHistoryQuery as error:
        raise HTTPException(status_code=422, detail=str(error)) from error


async def history_v2(query, token, runtime):
    if not query.character_id or not query.history_epoch or query.through_index is None:
        raise HTTPException(status_code=422, detail="新版历史必须指定角色、历史版本和查询上界")
    owner = await authenticated_user(runtime, token)
    return await invoke(
        queries(runtime).page,
        owner,
        query.character_id,
        query.history_epoch,
        after_index=query.after_index,
        through_index=query.through_index,
        direction=query.direction,
        limit=query.limit,
    )


def register_history_routes(router, get_runtime):
    @router.get("/history/state")
    async def state(character_id: str, authorization: str | None = Header(default=None), runtime=Depends(get_runtime)):
        if not character_id.strip() or len(character_id) > 64:
            raise HTTPException(status_code=422, detail="角色标识无效")
        owner = await authenticated_user(runtime, require_bearer_token(authorization))
        summary = await invoke(runtime.database_manager.conversation_service.history.state, owner, character_id)
        return {**summary, "user_id": owner, "character_id": character_id}

    @router.post("/media/status")
    async def status(
        request: MediaStatusRequest, authorization: str | None = Header(default=None), runtime=Depends(get_runtime)
    ):
        owner = await authenticated_user(runtime, require_bearer_token(authorization))
        return await invoke(
            queries(runtime).statuses,
            owner,
            request.character_id,
            request.history_epoch,
            [item.model_dump() for item in request.items],
        )

    @router.get("/media/messages/{message_uuid}/{purpose}")
    async def download(
        message_uuid: str,
        purpose: Literal["image", "user_audio", "assistant_tts"],
        character_id: str,
        history_epoch: str,
        authorization: str | None = Header(default=None),
        runtime=Depends(get_runtime),
    ):
        owner = await authenticated_user(runtime, require_bearer_token(authorization))
        info = await invoke(queries(runtime).download, owner, character_id, history_epoch, message_uuid, purpose)
        if info is None:
            raise HTTPException(status_code=404, detail="媒体不存在或无权访问")
        return FileResponse(info.path, media_type=info.mime_type, headers={"Cache-Control": "private, no-store"})
