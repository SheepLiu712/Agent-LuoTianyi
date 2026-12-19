"""用户接口总开关必须影响实际模型路由，并保持配置兼容。"""

from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

from src.domain.model_call import ModelCall
from src.infrastructure.models.service import LLMService

pytest_plugins = ("tests.integration.system.test_component_startup_admin",)


@pytest.mark.parametrize("enabled", [None, True, False])
@pytest.mark.parametrize(
    "kind,collection,register,interfaces",
    [
        ("llm", "available_llms", "register_llm_module", "llm_interfaces"),
        ("vlm", "available_vlms", "register_vlm_module", "vlm_interfaces"),
        ("audio", "available_audio_models", "register_audio_model_module", "audio_model_interfaces"),
    ],
)
async def test_switch_routes_calls_and_controls_advertised_types(enabled, kind, collection, register, interfaces):
    config = {
        collection: {
            "test": {
                "api_type": "openai",
                "model": "test",
                "api_key": "test-only",
                "base_url": "https://example.invalid/v1",
            }
        },
        "client_model_types": [{"id": "user", "name": "用户接口", "model_kind": kind}],
    }
    if enabled is not None:
        config["client_interfaces_enabled"] = enabled
    calls = []

    async def delegate(*args, **kwargs):
        calls.append((args, kwargs))
        return {"content": "client", "usage": {}}

    executor = SimpleNamespace(delegate=delegate)
    service = LLMService(config, client_llm_executor=executor)
    service.prompt_manager.add_template_from_str("test", "测试")
    supplier = getattr(service, interfaces)["test"]
    supplier.generate_response = AsyncMock(return_value={"content": "server", "usage": {}})
    module = getattr(service, register)(
        "test", {kind: {"name": "test", "client_model_type": "user"}, "prompt_name": "test"}
    )
    response = await module.generate_response(
        *([] if kind == "llm" else ["data:;base64,AA=="]), call=ModelCall.chat("r", "user")
    )
    assert (response if kind == "llm" else response["content"]) == ("server" if enabled is False else "client")
    assert len(calls) == (0 if enabled is False else 1)
    assert supplier.generate_response.await_count == (1 if enabled is False else 0)
    assert bool(service.get_client_model_types()) is (enabled is not False)


def test_admin_switch_roundtrip_preserves_bindings(admin_client):
    state = admin_client
    config = state.shell.config_store.read_raw()
    config["llm_service"]["available_audio_models"] = {
        "audio": {"api_type": "openai", "model": "audio", "api_key": "test-only", "base_url": "https://example.invalid"}
    }
    state.shell.config_store.write_raw(config)
    for enabled in (False, True):
        response = state.client.post(
            "/admin/api/llm/config/apply", headers=state.headers, json={"client_interfaces_enabled": enabled}
        )
        assert response.status_code == 200
        assert response.json()["written"], response.json()
        view = state.client.get("/admin/api/llm/config", headers=state.headers).json()
        assert view["client_interfaces_enabled"] is enabled
        persisted = state.shell.config_store.read_raw()
        assert persisted["agent_runtime"] == config["agent_runtime"]
        assert persisted["llm_service"]["client_model_types"] == config["llm_service"]["client_model_types"]


@pytest.mark.parametrize("key", ["", "   ", None, 123])
def test_disabling_without_server_key_rejects_save(admin_client, key):
    config = admin_client.shell.config_store.read_raw()
    config["llm_service"]["available_llms"]["main"]["api_key"] = key
    admin_client.shell.config_store.write_raw(config)
    response = admin_client.client.post(
        "/admin/api/llm/config/apply", headers=admin_client.headers, json={"client_interfaces_enabled": False}
    )
    assert response.json()["written"] is False
    assert admin_client.shell.config_store.read_raw() == config


@pytest.mark.parametrize("value", ["false", 0, None])
def test_invalid_switch_rejects_save(admin_client, value):
    config = admin_client.shell.config_store.read_raw()
    response = admin_client.client.post(
        "/admin/api/llm/config/apply", headers=admin_client.headers, json={"client_interfaces_enabled": value}
    )
    assert response.status_code == 422
    assert admin_client.shell.config_store.read_raw() == config
