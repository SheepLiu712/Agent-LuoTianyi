"""回复处理器的具名能力依赖；仅组合引用，不执行场景编排。"""

from dataclasses import dataclass

from src.agent.handlers.chat_memory import ChatMemoryPipeline
from src.agent.skills.cognitive.reply import ReplySkill
from src.agent.skills.cognitive.singing_decision import SingingDecisionSkill
from src.agent.skills.cognitive.singing_planner import SingingPlanner
from src.agent.skills.expression.singing import SingingSkill


@dataclass(frozen=True)
class ReplySkills:
    singing_decision: SingingDecisionSkill
    singing: SingingSkill
    reply: ReplySkill
    singing_planner: SingingPlanner
    memory: ChatMemoryPipeline | None = None
