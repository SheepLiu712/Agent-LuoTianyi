"""决策模型管理配置经过鉴权保存、重读及调用专用协议。"""

import httpx
import pytest

from src.infrastructure.models.service import LLMService
from src.web.admin.admin_interface import _collect_llm_api_key_names

from tests.integration.system.test_component_startup_admin import admin_client  # noqa: F401

ENDPOINT = "https://workspace.cn-beijing.maas.aliyuncs.com/compatible-mode/v1/systemone"


def configure(state, monkeypatch):
    monkeypatch.setenv("ADMIN_DECISION_KEY", "test-only")
    config = state.shell.config_store.read_raw()
    config["llm_service"]["available_decision_models"] = {
        "singing": {
            "api_type": "bailian-systemone",
            "endpoint": ENDPOINT,
            "api_key": "$ADMIN_DECISION_KEY",
            "model": "decision-model",
            "timeout_seconds": 12,
        }
    }
    config["agent_runtime"]["skills"]["singing_decision"] = {"decision": {"name": "singing"}, "other": "preserved"}
    state.shell.config_store.write_raw(config)
    return config


async def test_decision_admin_save_reload_register_and_call(admin_client, monkeypatch):
    state = admin_client
    original = configure(state, monkeypatch)
    view = state.client.get("/admin/api/llm/config", headers=state.headers).json()
    binding = next(item for item in view["module_bindings"] if item["kind"] == "decision")
    assert binding == {"kind": "decision", "path": "agent_runtime.skills.singing_decision", "interface_name": "singing"}
    interfaces = {"new": {**view["available_decision_models"]["singing"], "timeout_seconds": 9}}
    response = state.client.post(
        "/admin/api/llm/config/apply",
        headers=state.headers,
        json={
            "available_decision_models": interfaces,
            "module_bindings": [{**binding, "interface_name": "new"}],
        },
    )
    assert response.status_code == 200
    assert response.json()["written"], response.json()
    persisted = state.shell.config_store.read_raw()
    assert persisted["agent_runtime"]["skills"]["singing_decision"] == {
        "decision": {"name": "new"},
        "other": "preserved",
    }
    for key in ("available_llms", "available_vlms", "available_audio_models", "available_embeddings"):
        assert persisted["llm_service"].get(key) == original["llm_service"].get(key)
    reloaded = state.client.get("/admin/api/llm/config", headers=state.headers).json()
    assert reloaded["available_decision_models"] == interfaces
    assert "ADMIN_DECISION_KEY" in _collect_llm_api_key_names(persisted)
    resolved = state.shell.config_store.read_resolved()
    service = LLMService(resolved["llm_service"])
    module = service.register_decision_module("test", resolved["agent_runtime"]["skills"]["singing_decision"])
    requests = []

    def handle(request):
        requests.append(request)
        return httpx.Response(
            200,
            json={
                "model": "decision-model",
                "request_id": "admin-test",
                "answers": {"decision": {"type": "choice", "choice": "0"}},
                "usage": {"input_tokens": 2},
                "latency_ms": 1,
            },
        )

    client = httpx.AsyncClient
    monkeypatch.setattr(httpx, "AsyncClient", lambda **kwargs: client(transport=httpx.MockTransport(handle), **kwargs))
    assert await module.choose("请唱歌", ("请求演唱", "未请求演唱")) == 0
    assert str(requests[0].url) == ENDPOINT
    assert requests[0].headers["Authorization"] == "Bearer test-only"


@pytest.mark.parametrize(
    "patch",
    [
        {"endpoint": "https://example.invalid/compatible-mode/v1"},
        {"endpoint": "http://example.invalid/compatible-mode/v1/systemone"},
        {"api_key": "$UNRESOLVED_DECISION_TEST_KEY"},
        {"timeout_seconds": 0},
        {"timeout_seconds": True},
        {"model": "chat-model"},
        {"api_type": "openai"},
    ],
)
def test_invalid_decision_settings_do_not_write(admin_client, monkeypatch, patch):
    config = configure(admin_client, monkeypatch)
    interface = config["llm_service"]["available_decision_models"]["singing"]
    response = admin_client.client.post(
        "/admin/api/llm/config/apply",
        headers=admin_client.headers,
        json={"available_decision_models": {"singing": {**interface, **patch}}},
    )
    assert response.status_code == 200
    assert response.json()["written"] is False
    assert admin_client.shell.config_store.read_raw() == config


def test_decision_dangling_binding_and_old_draft(admin_client, monkeypatch):
    config = configure(admin_client, monkeypatch)
    invalid = admin_client.client.post(
        "/admin/api/llm/config/apply", headers=admin_client.headers, json={"available_decision_models": {}}
    )
    assert invalid.json()["written"] is False
    assert admin_client.shell.config_store.read_raw() == config
    saved = admin_client.client.post(
        "/admin/api/llm/config/apply",
        headers=admin_client.headers,
        json={"available_llms": config["llm_service"]["available_llms"]},
    )
    assert saved.json()["written"]
    assert admin_client.shell.config_store.read_raw() == config


def test_old_config_remains_editable_and_runtime_reports_missing_singing_decision(admin_client):
    config = admin_client.shell.config_store.read_raw()
    del config["llm_service"]["available_decision_models"]
    del config["agent_runtime"]["skills"]["singing_decision"]
    admin_client.shell.config_store.write_raw(config)

    view = admin_client.client.get("/admin/api/llm/config", headers=admin_client.headers).json()
    assert view["available_decision_models"] == {}
    result = admin_client.shell.validator.validate(admin_client.shell.config_store.read_resolved())
    assert not result["core_ok"]
    assert any(item["name"] == "agent.singing_decision" and item["status"] == "error" for item in result["items"])


def test_singing_selection_binding_round_trips_without_changing_other_settings(admin_client):
    state = admin_client
    original = state.shell.config_store.read_raw()
    view = state.client.get("/admin/api/llm/config", headers=state.headers).json()
    path = "agent_runtime.skills.singing_selection.llm_module"
    binding = next(item for item in view["module_bindings"] if item["path"] == path)
    assert binding["kind"] == "llm" and binding["interface_name"] == "main"
    assert binding["prompt_name"] == "singing_selection_prompt"
    assert binding["use_json"] is True and binding["params"] == {"max_tokens": 256}
    models = {**view["available_llms"], "flash": {**view["available_llms"]["main"], "model": "flash-offline"}}
    result = state.client.post(
        "/admin/api/llm/config/apply",
        headers=state.headers,
        json={"available_llms": models, "module_bindings": [{**binding, "interface_name": "flash"}]},
    ).json()
    assert result["written"], result
    expected = original["agent_runtime"]["skills"]
    expected["singing_selection"]["llm_module"]["llm"].update(name="flash", client_model_type="")
    assert state.shell.config_store.read_raw()["agent_runtime"]["skills"] == expected
    view = state.client.get("/admin/api/llm/config", headers=state.headers).json()
    assert {**binding, "interface_name": "flash"} in view["module_bindings"]


def test_missing_singing_selection_configuration_is_reported_with_full_path(admin_client):
    state = admin_client
    config = state.shell.config_store.read_raw()
    del config["agent_runtime"]["skills"]["singing_selection"]
    state.shell.config_store.write_raw(config)
    result = state.shell.validator.validate(config)
    assert result["core_ok"] is False
    assert any(
        item["status"] == "error" and "agent_runtime.skills.singing_selection.llm_module.llm.name" in item["message"]
        for item in result["items"]
    )
