import json

import pytest

from src.agent.memory._profile import UserProfileUpdater
from src.agent.memory.contracts import ProfileHistory
from src.domain.model_call import ModelCall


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
        result = await updater.update_profile(ProfileHistory("", ()), "既有画像", call=ModelCall.task())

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
        result = await updater.update_profile(ProfileHistory("", ()), "既有画像", call=ModelCall.task())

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
    assert await updater.update_profile(history, "小禾，大学生，洛天依的网友。", call=ModelCall.task()) == ""


@pytest.mark.asyncio
@pytest.mark.parametrize("source", ["user: ", "用户：", "[2026-12-19 10:00:00] user/text: "])
async def test_correct_one_fact_and_add_another_without_losing_contact_or_interests(source):
    changes = {
        "correct": [{"old": "大学生", "new": "教师", "quote": "大学生是弟弟，我是教师"}],
        "add": [{"new": "拉小提琴十年", "quote": "我拉小提琴十年了"}],
    }
    history = ProfileHistory("", (source + "大学生是弟弟，我是教师。我拉小提琴十年了。",))
    updater = UserProfileUpdater(Model(result=json.dumps(changes)))
    assert (
        await updater.update_profile(history, "小禾，大学生，喜欢摄影。", call=ModelCall.task())
        == "小禾，教师，喜欢摄影。拉小提琴十年"
    )


@pytest.mark.asyncio
async def test_profile_correction_needs_direct_evidence_and_keeps_distinct_facts():
    history = ProfileHistory("", ("user: 我不是学生，我是教师，母亲也是教师。室友阿鱼来了。",))
    changes = {
        "correct": [{"old": "学生", "new": "教师", "quote": "我不是学生，我是教师"}],
        "add": [{"new": "母亲也是教师", "quote": "母亲也是教师"}],
    }
    model = Model(result=json.dumps(changes))
    updater = UserProfileUpdater(model)
    assert await updater.update_profile(history, "小禾，学生。", call=ModelCall.task()) == "小禾，教师。母亲也是教师"
    changes["correct"][0].update(new="室友阿鱼", quote="室友阿鱼")
    model.result = json.dumps(changes)
    assert await updater.update_profile(history, "小禾，学生。", call=ModelCall.task()) == ""


@pytest.mark.asyncio
async def test_long_profile_without_change_skips_compression_and_warning(caplog, capture_project_log):
    capture_project_log("UserProfileUpdater")
    model = Model(result='{"add":[],"correct":[]}')
    with caplog.at_level("WARNING"):
        assert (
            await UserProfileUpdater(model).update_profile(
                ProfileHistory("", ()), "旧事实。" * 60, call=ModelCall.task()
            )
            == ""
        )
    assert model.calls == 1
    assert "画像变更无效" not in caplog.text


@pytest.mark.asyncio
@pytest.mark.parametrize("order", [[2, 1, 0, 3], [99], ["额外编造的事实"]])
async def test_compression_keeps_verified_correction_and_addition(order):
    from unittest.mock import AsyncMock

    history = ProfileHistory("", ("用户：我不是学生，我是教师。我喜欢弹琴。",))
    model = Model(
        result=json.dumps(
            {
                "correct": [{"old": "学生", "new": "教师", "quote": "我不是学生，我是教师"}],
                "add": [{"new": "喜欢弹琴", "quote": "我喜欢弹琴"}],
            }
        )
    )
    model.generate_rendered = AsyncMock(return_value=json.dumps({"order": order}))
    important = "和父亲住在一起，" + "甲" * 92 + "。"
    old = "职业是学生。" + "乙" * 103 + "。" + important
    result = await UserProfileUpdater(model).update_profile(history, old, call=ModelCall.task())
    assert model.calls == 1 and model.generate_rendered.await_count == 1
    if order[0] == 2:
        assert result == "职业是教师。" + important + "喜欢弹琴"
    else:
        assert result == ""


@pytest.mark.asyncio
async def test_correction_shortening_to_limit_does_not_require_compression():
    model = Model(
        result=json.dumps({"correct": [{"old": "大学生", "new": "教师", "quote": "不是大学生，是教师"}], "add": []})
    )
    history = ProfileHistory("", ("用户：不是大学生，是教师",))
    assert (
        await UserProfileUpdater(model).update_profile(history, "甲" * 198 + "大学生", call=ModelCall.task())
        == "甲" * 198 + "教师"
    )


@pytest.mark.asyncio
@pytest.mark.parametrize(("separator", "order"), [("。", [1, 0]), ("，", [0])])
async def test_valid_correction_does_not_erase_indivisible_history(separator, order):
    from unittest.mock import AsyncMock

    old = "职业是学生" + separator + "甲" * 195
    model = Model(
        result=json.dumps({"correct": [{"old": "学生", "new": "教师", "quote": "不是学生，是教师"}], "add": []})
    )
    model.generate_rendered = AsyncMock(return_value=json.dumps({"order": order}))
    history = ProfileHistory("", ("用户：不是学生，是教师",))
    assert await UserProfileUpdater(model).update_profile(history, old, call=ModelCall.task()) == old.replace(
        "学生", "教师"
    )
    assert model.generate_rendered.await_count == 1
