"""角色回复生成器只消费已经规范化的用户上下文。"""

from src.agent.context.models import UserContextSnapshot, UserPreferences
from src.agent.skills.cognitive._reply_resources import ReplyResources


def test_reply_generator_renders_typed_preferences():
    context = UserContextSnapshot(
        preferences=UserPreferences(address="林老师", expression="简洁", wish="像朋友一样聊", agreement="一起学音乐")
    )
    rendered = ReplyResources._build_preference_context(context)
    for expected in (
        "称呼：林老师",
        "表达习惯：简洁",
        "相处愿望：像朋友一样聊",
        "当前正式约定：一起学音乐",
        "历史材料",
    ):
        assert expected in rendered
