import asyncio
import copy
import time
from pathlib import Path
from types import SimpleNamespace

import pytest
from fastapi import HTTPException
from support.reply_capabilities import offline_selection_config
from support.users import seed_authenticated_user

from src.application.admin import qq_music_credential_refresh as qq_refresh_module
from src.application.admin.admin_shell import init_admin_shell, shutdown_admin_shell
from src.application.admin.auth import AdminAuthError, AdminAuthService
from src.application.admin.qq_music_credential_refresh import QQMusicCredentialRefreshService
from src.application.admin.runtime_supervisor import RuntimeSupervisor
from src.infrastructure.config.model_editor import apply_llm_config_draft, build_llm_config_view
from src.infrastructure.config.secrets import SecretStore
from src.infrastructure.config.store import ConfigStore
from src.infrastructure.config.validation import RuntimeConfigValidator
from src.infrastructure.observability import ObservabilityService
from src.infrastructure.persistence.database.database_service import DatabaseManager
from src.infrastructure.persistence.database.sql_database import DynamicComment
from src.infrastructure.persistence.song_knowledge import open_song_database
from src.server_runtime import ServerRuntime
from src.utils.helpers import apply_env_variables
from src.web.admin.admin_interface import _collect_llm_api_key_names


def minimal_config(tmp_path: Path) -> dict:
    prompt_dir = tmp_path / "prompts"
    prompt_dir.mkdir()
    for file_name in [
        "persona.json",
        "tone.json",
        "song_name_keywords.txt",
        "song_lyric_keywords.txt",
        "lyrics.json",
        "tts.yaml",
        "tts_interface.json",
    ]:
        (tmp_path / file_name).write_text("{}", encoding="utf-8")
    aliases_file = tmp_path / "public_term_aliases.json"
    aliases_file.write_text("[]", encoding="utf-8")
    (tmp_path / "knowledge").mkdir()
    (tmp_path / "ref_audio").mkdir()
    (tmp_path / "sing").mkdir()
    song_database = {"db_folder": str(tmp_path), "db_file": "knowledge_db.db"}
    open_song_database(song_database).dispose()
    return {
        "llm_service": {
            "prompt_manager": {"template_dir": str(prompt_dir)},
            "client_model_types": [
                {
                    "id": "main_chat",
                    "name": "对话模型",
                    "description": "测试类型",
                    "model_kind": "llm",
                    "requires_json": False,
                    "requires_thinking": False,
                }
            ],
            "available_llms": {
                "main": {
                    "api_type": "openai",
                    "model": "test",
                    "api_key": "key",
                    "base_url": "http://example.invalid",
                }
            },
            "available_embeddings": {
                "memory": {
                    "api_type": "siliconflow",
                    "model": "embed",
                    "api_key": "key",
                    "base_url": "https://example.invalid/v1",
                },
            },
            "available_rerankers": {
                "memory": {
                    "model": "rank",
                    "api_key": "key",
                    "timeout_seconds": 30,
                    "endpoint": "https://example.invalid/rerank",
                },
            },
            "available_decision_models": {
                "singing_request": {
                    "api_type": "bailian-systemone",
                    "endpoint": "https://example.invalid/compatible-mode/v1/systemone",
                    "api_key": "test",
                    "model": "decision-model",
                }
            },
            "available_vlms": {
                "vision": {
                    "api_type": "openai",
                    "model": "vision",
                    "api_key": "key",
                    "base_url": "http://example.invalid",
                }
            },
        },
        "database": {
            "message_token_ttl_seconds": 3600,
            "event_store": {"llm_module": {"llm": {"name": "main"}, "prompt_name": "p"}},
        },
        "infrastructure": {},
        "agent_runtime": {
            "chat_memory": {
                "embedding": {"name": "memory"},
                "rerank": {"name": "memory"},
                "public_aliases_file": str(aliases_file),
                "song_database": song_database,
            },
            "skills": {
                "jargon_recognition": {
                    "song_entity_linker": {
                        "songname_file": str(tmp_path / "song_name_keywords.txt"),
                        "lyric_file": str(tmp_path / "song_lyric_keywords.txt"),
                    }
                },
                "cognitive_maintenance": {
                    "user_profile": {"llm_module": {"llm": {"name": "main"}, "prompt_name": "p"}},
                    "conversation_compaction": {"llm_module": {"llm": {"name": "main"}, "prompt_name": "p"}},
                },
                "singing_selection": offline_selection_config("main"),
                "singing_decision": {"decision": {"name": "singing_request"}},
                "reply": {"llm_module": {"llm": {"name": "main"}, "prompt_name": "p"}},
                "singing": {
                    "song_emotion_tagger": {
                        "llm": {"name": "main"},
                        "prompt_name": "p",
                    },
                    "characters": {"luotianyi": {"resource_path": str(tmp_path / "sing")}},
                },
                "speaking": {
                    "characters": {
                        "luotianyi": {
                            "reference_audio_dir": str(tmp_path / "ref_audio"),
                            "reference_audio_lyrics": str(tmp_path / "lyrics.json"),
                            "server_config_path": str(tmp_path / "tts.yaml"),
                            "interface_config_path": str(tmp_path / "tts_interface.json"),
                        }
                    }
                },
                "image_understanding": {"vlm_module": {"vlm": {"name": "vision"}, "prompt_name": "p"}},
                "dynamic": {"diary_composer": {"llm_module": {"llm": {"name": "main"}, "prompt_name": "p"}}},
            },
            "character_registry": {
                "characters": {
                    "luotianyi": {
                        "static_variables_file": str(tmp_path / "persona.json"),
                        "llm_tone_mapping_file": str(tmp_path / "tone.json"),
                    }
                }
            },
        },
        "world": {
            "citywalk": {"amap": {"api_key": "$AMAP_KEY"}},
            "bili_dynamic_fetcher": {"bili_cookie_file": str(tmp_path / "missing_cookie.txt")},
            "auto_song_learner": {"qq_credential_file": str(tmp_path / "missing_qq.json")},
        },
    }


def test_admin_auth_requires_setup_token_and_login(tmp_path):
    auth = AdminAuthService(tmp_path / "admin_auth.json", tmp_path / "setup_token.txt")
    assert auth.status()["setup_required"] is True
    token = (tmp_path / "setup_token.txt").read_text(encoding="utf-8").strip()

    auth.setup(token, "password-123")
    assert auth.status()["configured"] is True

    login_result = auth.login("password-123")
    assert login_result["ok"] is True
    assert login_result["token"]

    try:
        auth.login("wrong-password")
    except AdminAuthError as exc:
        assert exc.status_code == 401
    else:
        raise AssertionError("bad admin password should fail")


def test_admin_require_admin_blocks_missing_session(tmp_path):
    auth = AdminAuthService(tmp_path / "admin_auth.json", tmp_path / "setup_token.txt")
    token = (tmp_path / "setup_token.txt").read_text(encoding="utf-8").strip()
    auth.setup(token, "password-123")

    login_result = auth.login("password-123")

    with pytest.raises(AdminAuthError) as exc_info:
        auth.require_admin(None)
    assert exc_info.value.status_code == 401

    auth.require_admin(login_result["token"])


def test_validator_blocks_core_but_only_disables_world(tmp_path, monkeypatch):
    monkeypatch.setenv("JWT_SECRET", "jwt")
    monkeypatch.setenv("AMAP_KEY", "amap")
    secret_store = SecretStore(tmp_path / "secrets.local.env")
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=secret_store)
    config = minimal_config(tmp_path)

    result = validator.validate(config)

    assert result["core_ok"] is True
    item_names = {item["name"] for item in result["items"]}
    assert "resource.song names" not in item_names
    assert "resource.lyrics" not in item_names
    assert "resource.song knowledge db" in item_names
    assert "resource.song name keywords" in item_names
    assert "resource.song lyric keywords" in item_names
    assert "resource.sing.characters.luotianyi.resource_path" in item_names
    assert "resource.sing.song_emotion_tagger.resource_path" not in item_names
    assert "llm_module.skill.singing.song_emotion_tagger" in item_names
    disabled_names = {item["name"] for item in result["world_disabled"]}
    assert {"citywalk", "bili_dynamic_fetcher", "auto_song_learner.qq_music"} <= disabled_names

    runtime_config = validator.apply_world_disablements(config, result)
    assert runtime_config["world"]["citywalk"]["enabled"] is False
    assert runtime_config["world"]["bili_dynamic_fetcher"]["enabled"] is False
    assert runtime_config["world"]["auto_song_learner"]["enabled"] is False


@pytest.mark.parametrize(
    "value",
    [None, True, "3600", 59, 86401, 3600.5],
)
def test_validator_rejects_invalid_message_token_ttl(tmp_path, monkeypatch, value):
    monkeypatch.setenv("JWT_SECRET", "jwt")
    monkeypatch.setenv("AMAP_KEY", "amap")
    validator = RuntimeConfigValidator(
        root_dir=tmp_path,
        secret_store=SecretStore(tmp_path / "secrets.local.env"),
    )
    config = minimal_config(tmp_path)
    config["database"]["message_token_ttl_seconds"] = value

    result = validator.validate(config)

    assert result["core_ok"] is False
    item = next(item for item in result["items"] if item["name"] == "config.database.message_token_ttl_seconds")
    assert item["status"] == "error"


def test_validator_warns_and_uses_safe_default_when_message_token_ttl_is_missing(
    tmp_path,
    monkeypatch,
):
    monkeypatch.setenv("JWT_SECRET", "jwt")
    monkeypatch.setenv("AMAP_KEY", "amap")
    validator = RuntimeConfigValidator(
        root_dir=tmp_path,
        secret_store=SecretStore(tmp_path / "secrets.local.env"),
    )
    config = minimal_config(tmp_path)
    del config["database"]["message_token_ttl_seconds"]

    result = validator.validate(config)

    item = next(item for item in result["items"] if item["name"] == "config.database.message_token_ttl_seconds")
    assert result["core_ok"] is True
    assert item["status"] == "warning"
    assert item["severity"] == "warning"
    assert "3600" in item["message"]


def test_validator_rejects_flat_singing_character_config(tmp_path, monkeypatch):
    monkeypatch.setenv("JWT_SECRET", "jwt")
    monkeypatch.setenv("AMAP_KEY", "amap")
    secret_store = SecretStore(tmp_path / "secrets.local.env")
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=secret_store)
    config = minimal_config(tmp_path)
    config["agent_runtime"]["skills"]["singing"] = {
        "luotianyi": {"resource_path": str(tmp_path / "sing")},
    }

    result = validator.validate(config)

    assert result["core_ok"] is False
    item = next(item for item in result["items"] if item["name"] == "resource.sing.characters")
    assert item["status"] == "error"


def test_validator_uses_custom_llm_api_keys_without_hardcoded_provider_keys(tmp_path, monkeypatch):
    monkeypatch.setenv("JWT_SECRET", "jwt")
    monkeypatch.setenv("AMAP_KEY", "amap")
    monkeypatch.setenv("CUSTOM_CHAT_API_KEY", "chat-key")
    monkeypatch.setenv("CUSTOM_VISION_API_KEY", "vision-key")
    for key in ["QWEN_API_KEY", "SILICONFLOW_API_KEY", "DEEPSEEK_API_KEY"]:
        monkeypatch.delenv(key, raising=False)
    secret_store = SecretStore(tmp_path / "secrets.local.env")
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=secret_store)
    config = minimal_config(tmp_path)
    config["llm_service"]["available_llms"]["main"]["api_key"] = "$CUSTOM_CHAT_API_KEY"
    config["llm_service"]["available_vlms"]["vision"]["api_key"] = "$CUSTOM_VISION_API_KEY"

    result = validator.validate(apply_env_variables(copy.deepcopy(config)))

    assert result["core_ok"] is True
    secret_names = {item["name"] for item in result["items"] if item["name"].startswith("secret.")}
    assert secret_names == {"secret.JWT_SECRET", "secret.AMAP_KEY"}
    assert _collect_llm_api_key_names(config) == {"CUSTOM_CHAT_API_KEY", "CUSTOM_VISION_API_KEY"}


@pytest.mark.parametrize(
    "kind, collection",
    [
        ("llm", "available_llms"),
        ("vlm", "available_vlms"),
        ("audio", "available_audio_models"),
    ],
)
@pytest.mark.parametrize("key_name", ["CUSTOM_MODEL_API_KEY", "QWEN_API_KEY"])
def test_validator_rejects_unresolved_referenced_model_key(tmp_path, monkeypatch, kind, collection, key_name):
    monkeypatch.setenv("JWT_SECRET", "jwt")
    monkeypatch.setenv("AMAP_KEY", "amap")
    monkeypatch.delenv(key_name, raising=False)
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=SecretStore(tmp_path / "secrets.local.env"))
    config = minimal_config(tmp_path)
    config["llm_service"][collection] = {
        "custom": {
            "api_type": "openai",
            "model": "custom-model",
            "base_url": "https://example.invalid/v1",
            "api_key": f"${key_name}",
        }
    }

    result = validator.validate(apply_env_variables(copy.deepcopy(config)))

    assert result["core_ok"] is False
    item = next(item for item in result["items"] if item["name"] == f"{kind}.custom")
    assert item["status"] == "error"
    assert "api_key 环境变量未解析" in item["message"]


def test_supervisor_blocks_start_when_core_validation_fails(tmp_path, monkeypatch):
    for key in ["JWT_SECRET", "AMAP_KEY"]:
        monkeypatch.delenv(key, raising=False)
    config_store = ConfigStore(tmp_path / "config.json", root_dir=tmp_path)
    config_store.write_raw(minimal_config(tmp_path), backup=False)
    secret_store = SecretStore(tmp_path / "secrets.local.env")
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=secret_store)
    observability = ObservabilityService({"db_path": str(tmp_path / "metrics.sqlite3")})
    supervisor = RuntimeSupervisor(
        config_store=config_store,
        secret_store=secret_store,
        validator=validator,
        observability=observability,
    )
    try:
        status = asyncio.run(supervisor.start())
        assert status["state"] == "blocked"
        assert status["validation"]["core_ok"] is False
    finally:
        observability.close()


def test_supervisor_reports_invalid_json_as_validation_error(tmp_path):
    config_path = tmp_path / "config.json"
    config_path.write_text('{"agent": {"bad": true,}', encoding="utf-8")
    config_store = ConfigStore(config_path, root_dir=tmp_path)
    secret_store = SecretStore(tmp_path / "secrets.local.env")
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=secret_store)
    observability = ObservabilityService({"db_path": str(tmp_path / "metrics.sqlite3")})
    supervisor = RuntimeSupervisor(
        config_store=config_store,
        secret_store=secret_store,
        validator=validator,
        observability=observability,
    )
    try:
        validation = supervisor.validate_current_config()
        assert validation["core_ok"] is False
        assert validation["items"][0]["name"] == "config.json"
        assert "不是合法 JSON" in validation["items"][0]["message"]

        status = asyncio.run(supervisor.start())
        assert status["state"] == "blocked"
        assert status["validation"]["items"][0]["name"] == "config.json"
    finally:
        observability.close()


def test_supervisor_reports_busy_transition_states(tmp_path):
    config_store = ConfigStore(tmp_path / "config.json", root_dir=tmp_path)
    secret_store = SecretStore(tmp_path / "secrets.local.env")
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=secret_store)
    observability = ObservabilityService({"db_path": str(tmp_path / "metrics.sqlite3")})
    supervisor = RuntimeSupervisor(
        config_store=config_store,
        secret_store=secret_store,
        validator=validator,
        observability=observability,
    )
    try:
        supervisor.state = "starting"
        assert supervisor.status()["busy"] is True
        supervisor.state = "stopping"
        assert supervisor.status()["busy"] is True
        supervisor.state = "stopped"
        assert supervisor.status()["busy"] is False
    finally:
        observability.close()


def test_server_main_runtime_dependency_reports_not_ready(tmp_path):
    from src.web.http.routes import get_runtime

    (tmp_path / "config.json").write_text("{}", encoding="utf-8")
    asyncio.run(init_admin_shell(root_dir=tmp_path, config_path="config.json"))
    try:
        try:
            get_runtime()
        except HTTPException as exc:
            assert exc.status_code == 503
            assert exc.detail["code"] == "SYSTEM_RUNTIME_NOT_READY"
        else:
            raise AssertionError("runtime dependency should reject when runtime is not started")
    finally:
        asyncio.run(shutdown_admin_shell())


def test_admin_success_access_log_filter_keeps_user_and_errors():
    import logging

    from src.utils.logger import AdminSuccessAccessLogFilter

    access_filter = AdminSuccessAccessLogFilter()

    admin_ok = logging.LogRecord(
        "uvicorn.access",
        logging.INFO,
        "",
        0,
        '%s - "%s %s HTTP/%s" %d',
        ("127.0.0.1:1234", "GET", "/admin/api/runtime/status", "1.1", 200),
        None,
    )
    admin_error = logging.LogRecord(
        "uvicorn.access",
        logging.INFO,
        "",
        0,
        '%s - "%s %s HTTP/%s" %d',
        ("127.0.0.1:1234", "GET", "/admin/api/runtime/status", "1.1", 500),
        None,
    )
    user_ok = logging.LogRecord(
        "uvicorn.access",
        logging.INFO,
        "",
        0,
        '%s - "%s %s HTTP/%s" %d',
        ("127.0.0.1:1234", "POST", "/auth/login", "1.1", 200),
        None,
    )

    assert access_filter.filter(admin_ok) is False
    assert access_filter.filter(admin_error) is True
    assert access_filter.filter(user_ok) is True


def test_access_log_filter_redacts_sensitive_query_parameters():
    import logging

    from src.utils.logger import AdminSuccessAccessLogFilter

    access_filter = AdminSuccessAccessLogFilter()
    record = logging.LogRecord(
        "uvicorn.access",
        logging.INFO,
        "",
        0,
        '%s - "%s %s HTTP/%s" %d',
        (
            "127.0.0.1:1234",
            "GET",
            (
                "/dynamics?username=alice&ToKeN=first-secret"
                "&%6dessage%5Ftoken=second-secret&token=third-secret"
                "&cursor=x%20y"
            ),
            "1.1",
            401,
        ),
        None,
    )

    assert access_filter.filter(record) is True
    rendered = record.getMessage()

    assert "first-secret" not in rendered
    assert "second-secret" not in rendered
    assert "third-secret" not in rendered
    assert rendered.count("REDACTED") == 3
    assert "username=alice" in rendered
    assert "cursor=x%20y" in rendered


def test_access_log_filter_redacts_fallback_message():
    import logging

    from src.utils.logger import AdminSuccessAccessLogFilter

    access_filter = AdminSuccessAccessLogFilter()
    record = logging.LogRecord(
        "uvicorn.access",
        logging.INFO,
        "",
        0,
        '127.0.0.1:1234 - "GET /history?%74oken=fallback-secret HTTP/1.1" 401',
        (),
        None,
    )

    assert access_filter.filter(record) is True
    assert "fallback-secret" not in record.getMessage()
    assert "REDACTED" in record.getMessage()


@pytest.mark.parametrize("legacy", [-1, True, None, "bad", float("nan")])
def test_legacy_qwen_setup_limits_do_not_block_production_validation(tmp_path, monkeypatch, legacy):
    monkeypatch.setenv("JWT_SECRET", "offline-jwt")
    monkeypatch.setenv("AMAP_KEY", "offline-amap")
    config = minimal_config(tmp_path)
    config["call_transport"] = {
        "enabled": True,
        "realtime_speech": {
            "enabled": True,
            "api_key": "offline",
            "model": "qwen3.5-omni-realtime",
            "endpoint": "wss://provider.invalid/realtime",
            "connect_timeout_seconds": legacy,
            "session_timeout_seconds": legacy,
        },
    }
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=SecretStore(tmp_path / "secrets.local.env"))
    assert validator.validate(config)["core_ok"] is True


@pytest.mark.parametrize("value", [0, -1, True, None, "30", float("nan"), float("inf")])
def test_invalid_call_setup_apply_does_not_write_or_restart(tmp_path, monkeypatch, value):
    from src.web.admin import admin_interface

    monkeypatch.setenv("JWT_SECRET", "offline-jwt")
    monkeypatch.setenv("AMAP_KEY", "offline-amap")
    config = minimal_config(tmp_path)
    store = ConfigStore(tmp_path / "config.json", root_dir=tmp_path)
    store.write_raw(config, backup=False)
    before = store.path.read_bytes()
    secrets = SecretStore(tmp_path / "secrets.local.env")
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=secrets)
    observability = ObservabilityService({"db_path": str(tmp_path / "metrics.sqlite3")})
    supervisor = RuntimeSupervisor(
        config_store=store, secret_store=secrets, validator=validator, observability=observability
    )
    shell = SimpleNamespace(
        config_store=store, secret_store=secrets, validator=validator, runtime_supervisor=supervisor
    )
    monkeypatch.setattr(admin_interface, "get_admin_shell", lambda: shell)
    try:
        result = asyncio.run(admin_interface.apply_llm_config({"call_setup_timeout": value}))
        assert result["ok"] is False
        assert result["written"] is False and result["restarted"] is False
        assert store.path.read_bytes() == before
        assert not (tmp_path / "backups").exists()
        assert supervisor.status()["state"] == "stopped"
        assert supervisor.status()["last_started_at"] is None
    finally:
        observability.close()


def test_llm_config_draft_updates_interfaces_and_bindings(tmp_path):
    config = minimal_config(tmp_path)
    view = build_llm_config_view(config)
    assert any(binding["path"] == "agent_runtime.skills.reply.llm_module" for binding in view["module_bindings"])

    payload = {
        "available_llms": {
            "main2": {
                "api_type": "openai",
                "model": "next-model",
                "api_key": "$QWEN_API_KEY",
                "base_url": "https://example.invalid/v1",
                "default_params": {"temperature": 0.3},
                "default_params_text": '{"temperature": 0.3}',
            }
        },
        "available_vlms": view["available_vlms"],
        "module_bindings": [
            {
                **binding,
                "interface_name": (
                    "main2" if binding["path"] == "agent_runtime.skills.reply.llm_module" else binding["interface_name"]
                ),
                "enable_thinking": binding["path"]
                in {
                    "agent_runtime.skills.reply.llm_module",
                    "agent_runtime.skills.image_understanding.vlm_module",
                },
                "use_json": binding["path"]
                in {
                    "agent_runtime.skills.reply.llm_module",
                    "agent_runtime.skills.image_understanding.vlm_module",
                },
                "params": (
                    {"temperature": 0.1}
                    if binding["path"] == "agent_runtime.skills.reply.llm_module"
                    else (
                        {"max_tokens": 512}
                        if binding["path"] == "agent_runtime.skills.image_understanding.vlm_module"
                        else binding.get("params", {})
                    )
                ),
            }
            for binding in view["module_bindings"]
        ],
    }

    next_config = apply_llm_config_draft(config, payload)

    assert "main2" in next_config["llm_service"]["available_llms"]
    assert "default_params_text" not in next_config["llm_service"]["available_llms"]["main2"]
    main_chat_llm = next_config["agent_runtime"]["skills"]["reply"]["llm_module"]["llm"]
    assert main_chat_llm["name"] == "main2"
    assert main_chat_llm["enable_thinking"] is True
    assert main_chat_llm["use_json"] is True
    assert main_chat_llm["params"] == {"temperature": 0.1}
    image_vlm_module = next_config["agent_runtime"]["skills"]["image_understanding"]["vlm_module"]
    assert image_vlm_module["enable_thinking"] is True
    assert image_vlm_module["use_json"] is True
    assert image_vlm_module["params"] == {"max_tokens": 512}


def test_validator_accepts_legacy_qq_music_credential(tmp_path, monkeypatch):
    monkeypatch.setenv("JWT_SECRET", "jwt")
    monkeypatch.setenv("AMAP_KEY", "amap")
    legacy_dir = tmp_path / "res" / "song_learner"
    legacy_dir.mkdir(parents=True)
    (legacy_dir / ".qq_music_credential.json").write_text("{}", encoding="utf-8")
    secret_store = SecretStore(tmp_path / "secrets.local.env")
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=secret_store)
    config = minimal_config(tmp_path)
    config["world"]["auto_song_learner"] = {
        "qq_credential_file": str(tmp_path / "config" / "qq_music_credential.json"),
        "songlearner_resource_dir": str(legacy_dir),
    }

    result = validator.validate(config)

    qq_item = next(item for item in result["items"] if item["name"] == "auto_song_learner.qq_music")
    assert qq_item["status"] == "ok"
    assert "旧路径" in qq_item["message"]


def test_qq_music_credential_refresh_runs_in_background(tmp_path, monkeypatch):
    config_store = ConfigStore(tmp_path / "config.json", root_dir=tmp_path)
    config_store.write_raw(
        {
            "world": {
                "auto_song_learner": {
                    "qq_credential_file": "config/qq_music_credential.json",
                    "songlearner_resource_dir": "res/song_learner",
                }
            }
        },
        backup=False,
    )
    credential_file = tmp_path / "config" / "qq_music_credential.json"
    legacy_file = tmp_path / "res" / "song_learner" / ".qq_music_credential.json"

    def fake_login(*, credential_file: Path, login_timeout: int, force_login: bool):
        assert login_timeout == 30
        assert force_login is True
        credential_file.parent.mkdir(parents=True, exist_ok=True)
        credential_file.write_text('{"musicid": 123}', encoding="utf-8")
        (credential_file.parent / "qq_login_qr.png").write_bytes(b"png")

    monkeypatch.setattr(qq_refresh_module.download_qq_song, "QQ_SDK_AVAILABLE", True)
    monkeypatch.setattr(qq_refresh_module.download_qq_song, "ensure_qr_login", fake_login)
    monkeypatch.setattr(qq_refresh_module.download_qq_song, "load_saved_credential", lambda path: {"musicid": 123})
    monkeypatch.setattr(qq_refresh_module.download_qq_song, "validate_credential", lambda credential: True)

    learner = SimpleNamespace(_credential_file=credential_file, qq_credential_valid=False)
    runtime = SimpleNamespace(
        world=SimpleNamespace(
            learn_sing_songs_tasks=[
                SimpleNamespace(auto_song_learner=learner),
            ],
        )
    )
    service = QQMusicCredentialRefreshService(
        root_dir=tmp_path,
        config_store=config_store,
        runtime_getter=lambda: runtime,
    )

    start_status = service.start(timeout_seconds=30)
    assert start_status["running"] is True

    for _ in range(50):
        status = service.status()
        if not status["running"]:
            break
        time.sleep(0.02)
    else:
        raise AssertionError("QQ music credential refresh did not finish")

    status = service.status()
    assert status["state"] == "success"
    assert status["success"] is True
    assert credential_file.exists()
    assert not legacy_file.exists()
    assert learner.qq_credential_valid is True


def test_audio_model_secret_references_are_visible():
    config = {
        "llm_service": {"available_audio_models": {"audio": {"api_key": "$AUDIO_MODEL_KEY"}}},
        "call_transport": {"realtime_speech": {"api_key": "$REALTIME_MODEL_KEY"}},
    }
    assert _collect_llm_api_key_names(config) == {"AUDIO_MODEL_KEY", "REALTIME_MODEL_KEY"}


@pytest.mark.parametrize("characters", [None, {"luotianyi": {"server_config_path": "missing/tts.yaml"}}])
def test_validator_allows_disabled_speaking_without_tts_resources(tmp_path, monkeypatch, characters):
    monkeypatch.setenv("JWT_SECRET", "jwt")
    monkeypatch.setenv("AMAP_KEY", "amap")
    config = minimal_config(tmp_path)
    config["agent_runtime"]["skills"]["speaking"] = {"enabled": False}
    if characters is not None:
        config["agent_runtime"]["skills"]["speaking"]["characters"] = characters
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=SecretStore(tmp_path / "secrets.local.env"))

    result = validator.validate(config)

    assert result["core_ok"] is True
    tts_items = [item for item in result["items"] if item["name"].startswith("resource.tts")]
    assert len(tts_items) == 1
    assert tts_items[0]["status"] == "disabled"


@pytest.mark.parametrize("value", [0, 1, None, "false", [], {}])
def test_validator_rejects_non_boolean_speaking_enabled(tmp_path, monkeypatch, value):
    monkeypatch.setenv("JWT_SECRET", "jwt")
    monkeypatch.setenv("AMAP_KEY", "amap")
    config = minimal_config(tmp_path)
    config["agent_runtime"]["skills"]["speaking"]["enabled"] = value
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=SecretStore(tmp_path / "secrets.local.env"))

    result = validator.validate(config)

    assert result["core_ok"] is False
    assert any(
        item["status"] == "error" and "agent_runtime.skills.speaking.enabled" in item["message"]
        for item in result["items"]
    )


@pytest.mark.parametrize("speaking", [{}, {"enabled": True}])
def test_validator_enabled_or_omitted_speaking_still_requires_tts_resources(tmp_path, monkeypatch, speaking):
    monkeypatch.setenv("JWT_SECRET", "jwt")
    monkeypatch.setenv("AMAP_KEY", "amap")
    config = minimal_config(tmp_path)
    config["agent_runtime"]["skills"]["speaking"] = speaking
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=SecretStore(tmp_path / "secrets.local.env"))

    result = validator.validate(config)

    assert result["core_ok"] is False
    assert any(item["name"] == "resource.tts" and item["status"] == "error" for item in result["items"])


@pytest.mark.parametrize(
    "path",
    [
        ("agent_runtime", "vector_store"),
        ("skills", "explicit_memory_intent"),
        ("skills", "memory_write"),
        ("skills", "memory_retrieval"),
        ("agent_runtime", "skills", "explicit_memory_intent"),
        ("agent_runtime", "skills", "memory_write"),
        ("database", "memory_store"),
    ],
)
@pytest.mark.asyncio
async def test_startup_and_validator_reject_retired_memory_options(tmp_path, monkeypatch, path):
    monkeypatch.setenv("JWT_SECRET", "jwt")
    monkeypatch.setenv("AMAP_KEY", "amap")
    config = minimal_config(tmp_path)
    parent = config
    for key in path[:-1]:
        parent = parent.setdefault(key, {})
    parent[path[-1]] = {}
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=SecretStore(tmp_path / "secrets.local.env"))

    result = validator.validate(config)

    assert result["core_ok"] is False
    item = next(item for item in result["items"] if item["name"] == ".".join(path))
    assert item["status"] == "error"
    assert ".".join(path) in item["message"]
    assert "migrate_memory_v1.py preflight" in item["message"]
    with pytest.raises(ValueError) as error:
        await ServerRuntime.initialize(config)
    assert ".".join(path) in str(error.value)
    assert "migrate_memory_v1.py preflight" in str(error.value)


def test_citywalk_disabled_does_not_require_amap_but_jwt_stays_required(tmp_path, monkeypatch):
    monkeypatch.setenv("JWT_SECRET", "jwt")
    monkeypatch.delenv("AMAP_KEY", raising=False)
    config = minimal_config(tmp_path)
    config["world"]["citywalk"]["enabled"] = False
    config["world"]["citywalk"]["characters"] = {"luotianyi": {"enabled": True}}
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=SecretStore(tmp_path / "secrets.local.env"))

    result = validator.validate(config)

    assert result["core_ok"] is True
    assert not any(item["name"] == "secret.AMAP_KEY" and item["status"] == "error" for item in result["items"])
    monkeypatch.delenv("JWT_SECRET", raising=False)
    assert validator.validate(config)["core_ok"] is False


@pytest.mark.asyncio
async def test_secrets_required_status_matches_citywalk_condition(tmp_path, monkeypatch):
    from src.web.admin import admin_interface

    config = minimal_config(tmp_path)
    config["world"]["citywalk"]["enabled"] = False
    store = ConfigStore(tmp_path / "config.json", root_dir=tmp_path)
    store.write_raw(config)
    secrets = SecretStore(tmp_path / "secrets.local.env")
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=secrets)
    shell = SimpleNamespace(config_store=store, secret_store=secrets, validator=validator)
    monkeypatch.setattr(admin_interface, "get_admin_shell", lambda: shell)

    status = await admin_interface.secrets_status()

    assert status["JWT_SECRET"]["required"] is True
    assert status.get("AMAP_KEY", {}).get("required", False) is False
    config["world"]["citywalk"]["enabled"] = True
    store.write_raw(config)
    assert (await admin_interface.secrets_status())["AMAP_KEY"]["required"] is True


@pytest.mark.parametrize(
    "task,value",
    [
        ("citywalk", "false"),
        ("auto_song_learner", 0),
        ("qq_music_credential_refresh", 1),
        ("song_knowledge", None),
        ("bili_dynamic_fetcher", []),
        ("dynamic_interaction", {}),
        ("diary", "false"),
        ("expired_event_cleanup", 1),
    ],
)
def test_validator_rejects_non_boolean_world_task_enabled(tmp_path, monkeypatch, task, value):
    monkeypatch.setenv("JWT_SECRET", "jwt")
    monkeypatch.setenv("AMAP_KEY", "amap")
    config = minimal_config(tmp_path)
    config["world"].setdefault(task, {})["enabled"] = value
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=SecretStore(tmp_path / "secrets.local.env"))

    result = validator.validate(config)

    assert result["core_ok"] is False
    assert any(item["name"] == f"world.{task}.enabled" and item["status"] == "error" for item in result["items"])


def test_citywalk_with_chat_memory_still_requires_amap(tmp_path, monkeypatch):
    monkeypatch.setenv("JWT_SECRET", "jwt")
    monkeypatch.setenv("AMAP_KEY", "amap")
    config = minimal_config(tmp_path)
    config["world"]["citywalk"] = {"enabled": True, "amap": {"api_key": "test"}}
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=SecretStore(tmp_path / "secrets.local.env"))
    result = validator.validate(config)

    assert result["core_ok"] is True
    citywalk = next(item for item in result["items"] if item["name"] == "citywalk")
    assert citywalk["status"] == "ok"
    assert validator.apply_world_disablements(config, result)["world"]["citywalk"]["enabled"] is True
    monkeypatch.delenv("AMAP_KEY")
    assert validator.validate(config)["core_ok"] is False


def test_explicit_disabled_world_does_not_read_bili_or_qq_credentials(tmp_path, monkeypatch):
    monkeypatch.setenv("JWT_SECRET", "jwt")
    config = minimal_config(tmp_path)
    config["world"]["citywalk"]["enabled"] = False
    config["world"]["bili_dynamic_fetcher"]["enabled"] = False
    config["world"]["auto_song_learner"]["enabled"] = False
    config["world"]["bili_dynamic_fetcher"]["bili_cookie_file"] = str(tmp_path / "do-not-read-cookie")
    config["world"]["auto_song_learner"]["qq_credential_file"] = str(tmp_path / "do-not-read-qq")
    original = Path.exists

    def guarded(self):
        if self.name.startswith("do-not-read"):
            pytest.fail("disabled task credential path was inspected")
        return original(self)

    monkeypatch.setattr(Path, "exists", guarded)
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=SecretStore(tmp_path / "secrets.local.env"))
    assert validator.validate(config)["core_ok"] is True


@pytest.mark.parametrize("world,path", [([], "world"), ({"citywalk": []}, "world.citywalk")])
def test_invalid_new_world_switch_container_is_a_validation_error(tmp_path, monkeypatch, world, path):
    monkeypatch.setenv("JWT_SECRET", "jwt")
    monkeypatch.setenv("AMAP_KEY", "amap")
    config = minimal_config(tmp_path)
    config["world"] = world
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=SecretStore(tmp_path / "secrets.local.env"))

    result = validator.validate(config)

    assert result["core_ok"] is False
    assert any(item["name"] == path and item["status"] == "error" for item in result["items"])
    assert validator.required_secret_keys(config) == ["JWT_SECRET", "AMAP_KEY"]


@pytest.mark.asyncio
async def test_admin_comment_enabled_announcements_keep_replies_available_without_memory(tmp_path, monkeypatch):
    from src.web.admin import admin_interface

    monkeypatch.setenv("JWT_SECRET", "admin-dynamic-test")
    database = DatabaseManager({"sql_db_folder": str(tmp_path), "sql_db_file": "admin-dynamic.sqlite"})
    shell = SimpleNamespace(runtime_supervisor=SimpleNamespace(runtime=SimpleNamespace(database_manager=database)))
    monkeypatch.setattr(admin_interface, "get_admin_shell", lambda: shell)
    published = await admin_interface.admin_create_system_dynamic({"content": "服务恢复公告", "allow_comment": True})
    post = published["item"]
    assert post["memory_status"] == "disabled"
    owner = seed_authenticated_user(database, "notice-reader")["user_uuid"]
    dynamics = database.dynamic_store
    ok, _, comment = dynamics.create_dynamic_comment(
        dynamic_id=post["id"], author_type="user", author_id=owner, owner_user_id=owner, content="谢谢"
    )
    assert ok and comment["memory_status"] == "disabled"
    assert [row["id"] for row in dynamics.list_pending_dynamic_comments_for_reply()] == [comment["id"]]
    reply_id, created = dynamics.create_agent_reply(
        identity="notice-reply",
        character_id="luotianyi",
        dynamic_id=post["id"],
        owner_user_id=owner,
        parent_comment_id=comment["id"],
        content="谢谢你的耐心等待",
    )
    assert created and dynamics.read_memory_status("comment", reply_id) == "disabled"
    assert not dynamics.pending_character_memory("luotianyi")
    assert dynamics.read_memory_permissions(owner, "luotianyi", post["id"], {comment["id"]}) == ("access_revoked", {})
    with database.open_sql_session() as db:
        legacy = db.get(DynamicComment, comment["id"])
        legacy.memory_policy, legacy.memory_status = "candidate", "pending"
        db.commit()
    dynamics.disable_legacy_system_comment_memory()
    assert dynamics.read_memory_status("comment", comment["id"]) == "disabled"
    assert [row["id"] for row in dynamics.list_pending_dynamic_comments_for_reply()] == [comment["id"]]
