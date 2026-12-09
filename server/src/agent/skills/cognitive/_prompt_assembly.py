from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime
from typing import Optional


@dataclass(frozen=True)
class RealizationPromptInput:
    scene: str
    character_name: str
    character_persona: str
    speaking_style: str
    user_persona: str
    preference_context: str
    conversation_history: str
    current_time: str
    reply_topic: str
    singing_context: str
    wants_singing: bool
    extra_knowledge: str


class RealizationPromptAssembler:
    """Builds prompt variables for the character reply generator."""

    def build(
        self,
        *,
        character_name: str,
        character_persona: str,
        speaking_style: str,
        reply_topic: str,
        user_nickname: str,
        user_description: str,
        scene: str = "chat",
        preference_context: str = "",
        conversation_history: str = "",
        fact_hits: Optional[list[str]] = None,
        memory_hits: Optional[list[str]] = None,
        singing_context: str = "",
        wants_singing: bool = False,
    ) -> RealizationPromptInput:
        return RealizationPromptInput(
            scene=scene,
            character_name=character_name,
            character_persona=character_persona,
            speaking_style=speaking_style,
            user_persona=self.build_user_persona(user_nickname, user_description),
            preference_context=preference_context,
            conversation_history=conversation_history or "无",
            current_time=datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
            reply_topic=reply_topic or "",
            singing_context=singing_context,
            wants_singing=wants_singing,
            extra_knowledge=self.build_extra_knowledge(fact_hits or [], memory_hits or []),
        )

    def build_user_persona(self, user_nickname: str, user_description: str) -> str:
        return (user_description or "").strip()

    def build_extra_knowledge(self, fact_hits: list[str], memory_hits: list[str]) -> str:
        merged: list[str] = []
        seen = set()
        for item in fact_hits + memory_hits:
            text = (item or "").strip()
            if not text or text in seen:
                continue
            seen.add(text)
            merged.append(text)
        if not merged:
            return "无"
        return "\n".join(merged)
