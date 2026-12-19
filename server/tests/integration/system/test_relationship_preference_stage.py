"""偏好保存经 Stage 和 Agent 更新当前交互上下文。"""

from types import SimpleNamespace

import pytest
from fastapi import HTTPException
from support.chat_connection import StubChatConnection
from support.context_support import make_context_factory
from support.stage_manager import make_stage_manager

import src.domain.agent as d
from src.adapter.websocket.chat import WebSocketAdapter
from src.agent import Agent
from src.agent.handlers.stimulus.interaction import InteractionEndingHandler
from src.agent.handlers.stimulus.relationship import NewRelationshipProposeHandler
from src.agent.handlers.stimulus.router import StimulusRouter
from src.agent.skills.cognitive._reply_resources import ReplyResources
from src.infrastructure.media import create_media_resolver
from src.web.http import UserInterface
from src.web.http.types import PreferenceOverwriteRequest


class ConversationService:
    def __init__(self) -> None:
        self.preferences = {"relationship": "旧关系", "speaking_style": "温柔"}

    def read_profile_description(self, user_id: str) -> str:
        assert user_id == "user-1"
        return "用户画像"

    def get_user_preferences(self, user_id: str) -> dict:
        assert user_id == "user-1"
        return dict(self.preferences)

    def save_user_preferences(self, user_id: str, preferences: dict) -> bool:
        assert user_id == "user-1"
        self.preferences = dict(preferences)
        return True

    def get_conversation_context_state(self, user_id: str, *, character_id: str) -> dict:
        assert user_id == "user-1"
        assert character_id in {"luotianyi", "miku"}
        return {"conversations": [], "summary": "", "context_count": 0}


class Socket:
    async def send_json(self, event) -> None:
        pass


class Connection(StubChatConnection):
    def __init__(self) -> None:
        super().__init__(Socket(), "user-1", "user")


def make_runtime():
    conversation = ConversationService()

    def get_agent(character_id: str) -> Agent:
        return Agent(
            character_id=character_id,
            stimulus_router=StimulusRouter(
                (
                    (d.StimulusKind.NEW_RELATIONSHIP_PROPOSE, NewRelationshipProposeHandler()),
                    (d.StimulusKind.INTERACTION_ENDING, InteractionEndingHandler()),
                )
            ),
        )

    manager = make_stage_manager(
        get_agent=get_agent,
        adapter=WebSocketAdapter(),
        get_context_factory=lambda character_id: make_context_factory(character_id=character_id, database=conversation),
        config={"offline_timeout": 10},
    )
    database = SimpleNamespace(
        conversation_service=conversation,
        credential_service=SimpleNamespace(check_message_token=lambda username, token: (True, "user-1")),
    )
    return SimpleNamespace(
        database_manager=database,
        stage_manager=manager,
        agent_runtime=SimpleNamespace(default_character_id="luotianyi"),
    )


@pytest.mark.asyncio
async def test_approved_preferences_update_online_and_retained_stage_before_returning() -> None:
    runtime = make_runtime()
    user_interface = UserInterface(runtime.database_manager, create_media_resolver())
    first_connection = Connection()
    stage = await runtime.stage_manager._test_chat_adapter._open(first_connection, "luotianyi")
    other_stage = await runtime.stage_manager._test_chat_adapter._open(Connection(), "miku")
    try:
        service = runtime.database_manager.conversation_service
        with pytest.raises(HTTPException) as error:
            await user_interface.overwrite_preference(
                PreferenceOverwriteRequest(username="user", token="token", preferences={"relationship": "朋友"}),
                runtime,
            )
        assert error.value.status_code == 426
        assert stage.context.user.read().preferences.agreement == ""
        service.preferences = {"address": "小林", "agreement": "一起学音乐"}
        await runtime.stage_manager.refresh_preferences("user-1", "luotianyi")
        assert "当前正式约定：一起学音乐" in ReplyResources._build_preference_context(stage.context.user.read())
        assert other_stage.context.user.read().preferences.address == ""
        await runtime.stage_manager._test_chat_adapter._close_connection(first_connection)
        service.preferences = {"address": "小夏"}
        await runtime.stage_manager.refresh_preferences("user-1", "luotianyi")
        assert stage.context.user.read().preferences.agreement == ""
        restored = await runtime.stage_manager._test_chat_adapter._open(Connection(), "luotianyi")
        assert restored.context.user.read().preferences.address == "小夏"
    finally:
        await runtime.stage_manager.close()
