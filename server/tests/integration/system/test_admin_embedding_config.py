"""管理端保存模型接口、绑定及旧配置兼容性。"""

import copy
import json
import re
from pathlib import Path

import pytest
from src.infrastructure.config.model_editor import apply_llm_config_draft, build_llm_config_view
from src.infrastructure.config.secrets import SecretStore
from src.infrastructure.config.store import ConfigStore
from src.infrastructure.config.validation import RuntimeConfigValidator
from src.infrastructure.models.service import LLMService
from src.infrastructure.persistence.song_knowledge import open_song_database
from src.web.admin.admin_interface import _collect_llm_api_key_names

from tests.integration.system.test_component_startup_admin import admin_client  # noqa: F401


@pytest.mark.parametrize("filename", ["config.json", "config.json.template"])
def test_checked_in_configs_pass_runtime_admin_validation(filename, tmp_path, monkeypatch):
    root = Path(__file__).resolve().parents[3]
    raw = (root / "config" / filename).read_text(encoding="utf-8")
    for key in {*re.findall(r"\$([A-Z][A-Z_0-9]*)", raw), "JWT_SECRET", "AMAP_KEY"}:
        monkeypatch.setenv(key, "test-only")
    monkeypatch.setenv("BAILIAN_DECISION_ENDPOINT", "https://example.test/compatible-mode/v1/systemone")
    # CI 配置校验需要占位资源路径，无需安装语音模型和歌曲数据。
    data, assets = tmp_path / "data", tmp_path / "assets"
    monkeypatch.setenv("AGENTLUO_DATA_DIR", str(data))
    monkeypatch.setenv("AGENTLUO_ASSET_DIR", str(assets))
    (data / "singing/luotianyi").mkdir(parents=True)
    knowledge = data / "knowledge"
    knowledge.mkdir()
    open_song_database({"db_folder": str(knowledge), "db_file": "knowledge_db.db"}).dispose()
    for name in ("song_name_keywords.txt", "song_lyric_keywords.txt"):
        (knowledge / name).touch()
    tts = assets / "tts/luotianyi"
    (tts / "reference_audio").mkdir(parents=True)
    for name in ("reference_audio/lrc.json", "tts_infer.yaml", "tts_interface_config.json"):
        (tts / name).touch()
    config = ConfigStore(root / "config" / filename, root_dir=root).read_resolved()
    validation = RuntimeConfigValidator(root_dir=root, secret_store=SecretStore(tmp_path / "secrets.env")).validate(
        config
    )
    errors = [item for item in validation["items"] if item["status"] == "error"]
    assert validation["core_ok"], json.dumps(errors, ensure_ascii=False, indent=2)


def embedding_config():
    return {
        "api_type": "siliconflow",
        "model": "text-embedding-v4",
        "api_key": "$ADMIN_EMBED_KEY",
        "base_url": "https://dashscope.aliyuncs.com/compatible-mode/v1",
        "max_attempts": 2,
        "connect_timeout_seconds": 3,
        "read_timeout_seconds": 8,
        "request_timeout_seconds": 9,
        "total_timeout_seconds": 20,
    }


def configure(state, monkeypatch):
    monkeypatch.setenv("ADMIN_EMBED_KEY", "test-only")
    config = state.shell.config_store.read_raw()
    config["llm_service"]["available_embeddings"] = {"embed": embedding_config()}
    config["agent_runtime"]["chat_memory"]["embedding"] = {"name": "embed"}
    state.shell.config_store.write_raw(config)
    return config


def test_embedding_admin_save_reload_bind_and_register(admin_client, monkeypatch):
    state = admin_client
    original = configure(state, monkeypatch)
    view = state.client.get("/admin/api/llm/config", headers=state.headers).json()
    assert view["available_embeddings"] == {"embed": embedding_config()}
    binding = next(b for b in view["module_bindings"] if b["kind"] == "embedding")
    assert binding == {"path": "agent_runtime.chat_memory", "kind": "embedding", "interface_name": "embed"}
    interfaces = {"replacement": {**embedding_config(), "model": "new-model"}}
    response = state.client.post(
        "/admin/api/llm/config/apply",
        headers=state.headers,
        json={
            "available_embeddings": interfaces,
            "module_bindings": [{**binding, "interface_name": "replacement"}],
        },
    )
    assert response.status_code == 200
    assert response.json()["written"], response.json()
    persisted = state.shell.config_store.read_raw()
    assert persisted["llm_service"]["available_embeddings"] == interfaces
    assert persisted["agent_runtime"]["chat_memory"] == {
        **original["agent_runtime"]["chat_memory"],
        "embedding": {"name": "replacement"},
    }
    for key in ("available_llms", "available_vlms", "available_audio_models", "client_model_types"):
        assert persisted["llm_service"].get(key) == original["llm_service"].get(key)
    reloaded = state.client.get("/admin/api/llm/config", headers=state.headers).json()
    assert reloaded["available_embeddings"] == interfaces
    assert "ADMIN_EMBED_KEY" in _collect_llm_api_key_names(persisted)
    # 用保存后解析的配置创建真实工厂和模块，不调用供应商网络。
    resolved = state.shell.config_store.read_resolved()
    service = LLMService.__new__(LLMService)
    service.config = resolved["llm_service"]
    service.embedding_interfaces = service._create_embedding_interfaces()
    service.embedding_modules = {}
    module = service.register_embedding_module("admin-test", resolved["agent_runtime"]["chat_memory"])
    assert module.model == "new-model"


@pytest.mark.parametrize(
    "patch",
    [
        {"api_key": "$MISSING_ADMIN_EMBED_SECRET"},
        {"base_url": "not-a-url"},
        {"max_attempts": 0},
        {"read_timeout_seconds": -1},
        {"api_type": "unknown"},
    ],
)
def test_invalid_embedding_config_does_not_write(admin_client, monkeypatch, patch):
    state = admin_client
    original = configure(state, monkeypatch)
    response = state.client.post(
        "/admin/api/llm/config/apply",
        headers=state.headers,
        json={"available_embeddings": {"embed": {**embedding_config(), **patch}}},
    )
    assert response.status_code == 200
    assert response.json()["written"] is False
    assert state.shell.config_store.read_raw() == original
    assert "restart" not in state.shell.runtime_supervisor.calls


@pytest.mark.parametrize(
    "payload",
    [
        {"available_embeddings": {}},
        {"module_bindings": [{"path": "agent_runtime.chat_memory", "kind": "embedding", "interface_name": "missing"}]},
    ],
)
def test_dangling_embedding_binding_blocks_save(admin_client, monkeypatch, payload):
    original = configure(admin_client, monkeypatch)
    response = admin_client.client.post("/admin/api/llm/config/apply", headers=admin_client.headers, json=payload)
    assert response.json()["written"] is False
    assert admin_client.shell.config_store.read_raw() == original


@pytest.mark.parametrize(
    "payload",
    [
        {"available_embeddings": []},
        {"available_embeddings": {"": {}}},
        {"module_bindings": [{"path": "missing", "kind": "embedding", "interface_name": "embed"}]},
    ],
)
def test_malformed_embedding_draft_returns_validation_error(admin_client, monkeypatch, payload):
    original = configure(admin_client, monkeypatch)
    response = admin_client.client.post("/admin/api/llm/config/apply", headers=admin_client.headers, json=payload)
    assert response.status_code == 422
    assert admin_client.shell.config_store.read_raw() == original


def test_legacy_draft_preserves_new_model_configuration(admin_client, monkeypatch):
    original = configure(admin_client, monkeypatch)
    updated = apply_llm_config_draft(original, {"available_llms": original["llm_service"]["available_llms"]})
    assert updated == original
    legacy = copy.deepcopy(original)
    del legacy["llm_service"]["available_embeddings"]
    del legacy["agent_runtime"]["chat_memory"]["embedding"]
    assert build_llm_config_view(legacy)["available_embeddings"] == {}
    assert not any(
        item["name"].startswith("embedding.") for item in admin_client.shell.validator.validate(legacy)["items"]
    )


@pytest.mark.parametrize(
    "raw",
    [
        None,
        "{broken",
        "{}",
        "[1]",
        '[{"alias":"教主","canonical_name":"ilem","description":1}]',
        '[{"alias":" ","canonical_name":"ilem","description":""}]',
        '[{"alias":"教主","canonical_name":" ","description":""}]',
        '[{"alias":"教主","canonical_name":"ilem","description":""},'
        '{"alias":" 教主 ","canonical_name":"other","description":""}]',
    ],
)
def test_admin_and_runtime_reject_same_invalid_public_alias_file(raw, tmp_path):
    from types import SimpleNamespace

    from src.agent_runtime.chat_memory import build_chat_memory

    filename = tmp_path / "public_term_aliases.json"
    if raw is not None:
        filename.write_text(raw, encoding="utf-8")
    chat_memory = {"public_aliases_file": str(filename)}
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=SecretStore(tmp_path / "secrets.env"))
    entries = validator._validate_core_resources({"agent_runtime": {"chat_memory": chat_memory}})
    item = next(item for item in entries if item.name == "agent_runtime.chat_memory.public_aliases_file")
    assert item.status == "error"
    with pytest.raises(ValueError, match="公共术语别名") as exc:
        build_chat_memory(chat_memory, llm_service=None, database=SimpleNamespace(), character_ids={"luotianyi"})
    assert str(exc.value) == item.message
