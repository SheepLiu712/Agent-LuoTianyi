"""真实模型手动回归，验证现行画像提案入口。"""

import pytest

from src.agent.memory import Memory
from src.agent.memory._profile import UserProfileUpdater
from src.agent.memory.contracts import MemoryAccess, ProfileHistory, UserProfileSnapshot
from src.domain.model_call import ModelCall
from src.infrastructure.models.service import LLMService
from src.utils.helpers import load_config

CHARACTER_ID = "luotianyi"
USER_ID = "profile-test-user"


@pytest.fixture
def profile_model():
    config = load_config("config/config.json")
    models = LLMService(config["llm_service"])
    profile = config["agent_runtime"]["skills"]["cognitive_maintenance"]["user_profile"]
    return models.register_llm_module("test_user_profile_updater", profile["llm_module"])


@pytest.mark.real_llm
@pytest.mark.asyncio
async def test_propose_user_profile_with_real_llm_optional(profile_model):
    memory = Memory(
        character_ids=frozenset({CHARACTER_ID}),
        profile_updaters={CHARACTER_ID: UserProfileUpdater(profile_model)},
    )
    access = MemoryAccess(CHARACTER_ID, USER_ID)
    proposal = await memory.propose_user_profile(
        access,
        ProfileHistory(
            "用户反复提到喜欢薄荷巧克力和天文馆。",
            ("用户：我周末又去了天文馆，顺便买了薄荷巧克力。",),
        ),
        UserProfileSnapshot(USER_ID, ""),
        call=ModelCall.server("r", USER_ID),
    )
    assert proposal is not None
    assert (
        await memory.propose_user_profile(
            access,
            ProfileHistory("普通寒暄。", ("用户：你好",)),
            UserProfileSnapshot(USER_ID, proposal.description),
            call=ModelCall.server("r", USER_ID),
        )
        is None
    )
