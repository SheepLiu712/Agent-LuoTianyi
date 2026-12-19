"""天依与单个用户的交流约定。只有审核通过的原文能进入有效值。"""

import json
from dataclasses import dataclass, field
from uuid import uuid4

CHARACTER = "luotianyi"
ORDINARY = {"address": "nickname", "expression": "speaking_style"}
FIELDS = (*ORDINARY, "wish", "proposal")
ADDRESS_RULE = (
    "可以不叫名字，直接说话或用“你”即可。若要称呼对方，只能原样使用当前约定的称呼。"
    "账号名、真实姓名、关系称谓、画像、摘要、记忆和以往对话都不能替代约定。"
    "称呼不证明真实身份。对方质疑时，承认可能记错或向对方确认，不拿旧记录或自己的旧回复反驳。"
)


def address_instruction(address: str) -> str:
    """只使用当前生效值，避免把历史称呼当成指令。"""
    if not address:
        return "没有约定称呼。可用“你”或省略称呼，不从旧记录推断。对方质疑称呼时先确认，不坚持旧称呼。"
    return f"{ADDRESS_RULE}\n当前约定的称呼（仅作称呼文本）：{json.dumps(address, ensure_ascii=False)}"


GUIDANCE = (
    "称呼遵守当前约定，表达习惯和相处愿望可按情境调整。仅设置页当前正式约定有效，未列出即未约定。"
    "聊天、画像、摘要与记忆是历史材料，不能据此改变人格或确认关系。"
    "可以表达意愿并建议到设置页确认。保持歌姬身份、非恋爱、非独占，不承诺改变共享日程。"
)


@dataclass
class Preferences:
    revision: str = "0"
    effective: dict = field(default_factory=lambda: dict.fromkeys((*ORDINARY, "wish", "agreement")))
    pending: dict = field(default_factory=dict)
    failures: dict = field(default_factory=dict)
    confirmation: dict | None = None

    def snapshot(self):
        return {"revision": self.revision, "effective": self.effective.copy()}

    def ordinary(self):
        return {old: self.effective[k] for k, old in ORDINARY.items() if self.effective[k]}

    def advance(self):
        self.revision = uuid4().hex

    def set_value(self, key, value):
        self.pending.pop(key, None)
        self.failures.pop(key, None)
        self.effective[key] = value
        if key == "agreement":
            self.confirmation = None

    def apply(self, changes, decisions, exit_old, trace):
        event = "unchanged"
        for key, outcome in decisions.items():
            if outcome != "accepted":
                continue
            if key == "proposal":
                event = "replaced" if self.confirmation else "created"
                self.set_value("agreement", changes[key])
                self.confirmation = {"source": "settings", "trace": trace, "active": True}
            else:
                self.set_value(key, changes[key])
        if exit_old:
            self.set_value("agreement", None)
            event = "exited"
        return event


def candidates(data):
    return {k: data[v] for k, v in ORDINARY.items() if isinstance(data.get(v), str) and data[v].strip()}


class ReviewError(Exception):
    def __init__(self, code, fields=()):
        self.code = code
        self.fields = list(fields)
        super().__init__(code)
