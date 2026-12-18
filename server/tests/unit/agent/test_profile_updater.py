import json

import pytest

from src.agent.memory._profile import UserProfileUpdater
from src.agent.memory.contracts import ProfileHistory


class Model:
    def __init__(self, result=None, error=None):
        self.result = result
        self.error = error
        self.calls = 0

    async def generate_response(self, **_kwargs):
        self.calls += 1
        if self.error is not None:
            raise self.error
        return self.result


@pytest.mark.asyncio
async def test_profile_model_failure_warns_once_and_preserves_profile(caplog, capture_project_log):
    capture_project_log("UserProfileUpdater")
    model = Model(error=RuntimeError("model unavailable"))
    updater = UserProfileUpdater(model)

    with caplog.at_level("WARNING"):
        result = await updater.update_profile(ProfileHistory("", ()), "既有画像")

    assert result == ""
    assert model.calls == 1
    warnings = [record for record in caplog.records if "User profile update LLM call failed" in record.message]
    assert len(warnings) == 1
    assert warnings[0].levelname == "WARNING"


@pytest.mark.asyncio
async def test_profile_no_update_is_not_reported_as_model_failure(caplog, capture_project_log):
    capture_project_log("UserProfileUpdater")
    model = Model(result="no_update")
    updater = UserProfileUpdater(model)

    with caplog.at_level("WARNING"):
        result = await updater.update_profile(ProfileHistory("", ()), "既有画像")

    assert result == ""
    assert model.calls == 1
    assert not [record for record in caplog.records if "User profile update LLM call failed" in record.message]


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "response",
    [
        "室友阿鱼",
        '{"correct":[{"old":"小禾，大学生","new":"室友阿鱼","quote":"室友阿鱼"}],"add":[]}',
        '{"correct":[{"old":"网友","new":"室友阿鱼","quote":"室友阿鱼"}],"add":[]}',
        '{"correct":[],"add":[{"new":"擅长吉他","quote":"我会弹吉他"}]}',
        '{"correct":[],"add":[{"new":"喜欢音乐","quote":"室友阿鱼"},{"new":"教师","quote":"我是教师"}]}',
        json.dumps({"correct": [], "add": [{"new": "长" * 200, "quote": "室友阿鱼"}]}),
    ],
)
async def test_unverified_output_cannot_replace_or_truncate_profile(response):
    history = ProfileHistory("", ("user: 室友阿鱼今天过来玩。", "用户：真的吗？\n角色：我会弹吉他"))
    updater = UserProfileUpdater(Model(result=response))
    assert await updater.update_profile(history, "小禾，大学生，洛天依的网友。") == ""


@pytest.mark.asyncio
@pytest.mark.parametrize("source", ["user: ", "用户：", "[2026-12-19 10:00:00] user/text: "])
async def test_correct_one_fact_and_add_another_without_losing_contact_or_interests(source):
    changes = {
        "correct": [{"old": "大学生", "new": "教师", "quote": "大学生是弟弟，我是教师"}],
        "add": [{"new": "拉小提琴十年", "quote": "我拉小提琴十年了"}],
    }
    history = ProfileHistory("", (source + "大学生是弟弟，我是教师。我拉小提琴十年了。",))
    updater = UserProfileUpdater(Model(result=json.dumps(changes)))
    assert await updater.update_profile(history, "小禾，大学生，喜欢摄影。") == "小禾，教师，喜欢摄影。拉小提琴十年"


@pytest.mark.asyncio
async def test_profile_correction_needs_direct_evidence_and_keeps_distinct_facts():
    history = ProfileHistory("", ("user: 我不是学生，我是教师，母亲也是教师。室友阿鱼来了。",))
    changes = {
        "correct": [{"old": "学生", "new": "教师", "quote": "我不是学生，我是教师"}],
        "add": [{"new": "母亲也是教师", "quote": "母亲也是教师"}],
    }
    model = Model(result=json.dumps(changes))
    updater = UserProfileUpdater(model)
    assert await updater.update_profile(history, "小禾，学生。") == "小禾，教师。母亲也是教师"
    changes["correct"][0].update(new="室友阿鱼", quote="室友阿鱼")
    model.result = json.dumps(changes)
    assert await updater.update_profile(history, "小禾，学生。") == ""
