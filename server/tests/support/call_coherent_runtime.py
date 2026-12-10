"""Deterministic external ports for the production call component graph."""

from __future__ import annotations

import json
import threading
import wave
from types import SimpleNamespace

from src.infrastructure.models.embedding.module import EmbeddingModule
from src.infrastructure.models.rerank import RerankModule
from src.infrastructure.persistence.database.vector_store import Document
from support.offline_memory_models import OfflineMemoryEmbedding, OfflineMemoryReranker
from support.reply_capabilities import offline_selection_config


class DeterministicLLMModule:
    def __init__(self, name: str) -> None:
        self.name = name
        self.params = {}
        self.prompt_template = SimpleNamespace(get_variables=list, render=lambda **values: str(values))
        self.calls: list[dict[str, object]] = []

    async def generate_response(self, **kwargs) -> str:
        self.calls.append(kwargs)
        if self.name.startswith("skill.call_summary."):
            return "用户与角色讨论了音乐喜好，并约定之后继续交流。"
        if self.name.startswith("skill.reply."):
            topic = str(kwargs.get("reply_topic") or "")
            if "刚刚接通" in topic:
                return "[中性]你好，我在这里。"
            if "主动开启" in topic:
                return "[中性]我们聊聊今天有什么开心的事吧。"
            if "告别" in topic:
                return "[中性]那我们下次再聊，再见。"
            return "[中性]我记得你喜欢音乐，我们继续聊吧。"
        if self.name.startswith("skill.cognitive_maintenance.profile."):
            return "NO_UPDATE"
        return "{}"


class DeterministicLLMService:
    def __init__(self, config=None, **_kwargs) -> None:
        self.config = {} if config is None else config
        self.modules: dict[str, DeterministicLLMModule] = {}
        self.rerank_interfaces = {name: OfflineMemoryReranker() for name in self.config.get("available_rerankers", {})}

    def ensure_dependencies(self) -> None:
        return None

    def register_llm_module(self, name, _config, *, stream=False):
        module = DeterministicLLMModule(name)
        self.modules[name] = module
        return module

    def register_vlm_module(self, name, _config):
        return DeterministicLLMModule(name)

    def register_audio_model_module(self, name, _config):
        return DeterministicLLMModule(name)

    def register_decision_module(self, name, _config):
        # 通话只需要完成装配，演唱意图判断只在普通聊天调用。
        return object()

    def register_embedding_module(self, name, config):
        provider = self.config["available_embeddings"][config["embedding"]["name"]]
        return EmbeddingModule(name, OfflineMemoryEmbedding(provider["model"]))

    def register_rerank_module(self, name, config):
        return RerankModule(name, self.rerank_interfaces[config["rerank"]["name"]])


class DeterministicVectorStore:
    enabled = True

    async def embed_query(self, query):
        return [1.0]

    def __init__(self) -> None:
        self.searches: list[tuple[str, str, int]] = []
        self.closed = False

    async def search(self, user_id: str, query: str, k: int = 5, **_kwargs):
        self.searches.append((user_id, query, k))
        return [(Document("用户喜欢音乐", {"user_id": user_id}, id="memory-vector-1"), 0.95)]

    def add_documents(self, _documents):
        return []

    def upsert_documents(self, _documents, ids):
        return list(ids)

    def delete_documents(self, _doc_ids):
        return True

    def update_document(self, _doc_id, _document):
        return True

    def get_document_by_id(self, _doc_ids):
        return []

    def delete_user_records(self, _user_id):
        return 0

    def delete_user_records_strict(self, _user_id):
        return 0

    def close(self):
        self.closed = True


class DeterministicCallTTSModule:
    """External TTS backend fake; production SpeakingSkill/AsyncTTS remain real."""

    def __init__(self) -> None:
        self.calls: list[str] = []
        self.formal_started = threading.Event()
        self.formal_cancelled = threading.Event()

    def stream_synthesize_call_pcm_with_tone(self, text, _tone, *, cancel_event):
        self.calls.append(text)
        if "我记得你喜欢音乐" not in text:
            yield b"\x01\x00\x02\x00"
            return
        self.formal_started.set()
        yield b"\x03\x00\x04\x00"
        yield b"\x05\x00\x06\x00"
        cancel_event.wait()
        if cancel_event.is_set():
            self.formal_cancelled.set()

    def stream_synthesize_speech_with_tone(self, text, tone, *, cancel_event):
        yield from self.stream_synthesize_call_pcm_with_tone(text, tone, cancel_event=cancel_event)


class NoopMediaResolver:
    def resolve(self, *_args, **_kwargs):
        raise AssertionError("call component evidence must not resolve media")

    def ensure_dependencies(self):
        return None


def runtime_config(tmp_path) -> dict[str, object]:
    persona = tmp_path / "persona.json"
    persona.write_text(
        json.dumps(
            {
                "character_name": "测试角色",
                "character_persona": "温柔可靠",
                "speaking_style": "自然简短",
            },
            ensure_ascii=False,
        ),
        encoding="utf-8",
    )
    tones = tmp_path / "tones.json"
    tones.write_text(
        json.dumps(
            {
                "llm_tone_to_tts_tone": {"中性": "normal"},
                "llm_tone_to_l2d_expression": {"中性": "smile"},
            },
            ensure_ascii=False,
        ),
        encoding="utf-8",
    )
    apology = tmp_path / "call-apology.wav"
    with wave.open(str(apology), "wb") as audio:
        audio.setparams((1, 2, 24000, 0, "NONE", "not compressed"))
        audio.writeframes(b"\0\0" * 480)
    manifest = tmp_path / "prepared.json"
    manifest.write_text(
        json.dumps(
            [
                {"name": f"call_apology_{scene}_1", "audio_path": apology.name, "text": "Sorry", "expression": "normal"}
                for scene in ("opening", "turn", "silence")
            ]
        ),
        encoding="utf8",
    )
    songs = tmp_path / "songs"
    songs.mkdir()
    return {
        "omni_prompt_file": "res/agent/prompts/realtime_call_prompt.json",
        "skills": {
            "prepared_speech": {"characters": {"luotianyi": {"manifest": str(manifest)}}},
            "singing_selection": offline_selection_config(),
            "reply": {"llm_module": {"llm": {"name": "test"}}},
            "memory_write": {"llm_module": {"llm": {"name": "test"}}},
            "cognitive_maintenance": {"user_profile": {"llm_module": {"llm": {"name": "test"}}}},
            "call_summary": {"llm_module": {"llm": {"name": "test"}}},
            "speaking": {"characters": {"luotianyi": {}}},
            "singing": {"characters": {"luotianyi": {"resource_path": str(songs)}}},
        },
        "character_registry": {
            "characters": {
                "luotianyi": {
                    "default_target": True,
                    "static_variables_file": str(persona),
                    "llm_tone_mapping_file": str(tones),
                }
            }
        },
    }
