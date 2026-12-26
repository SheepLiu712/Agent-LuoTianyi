"""真实评测不得从服务端的默认百炼密钥取值。"""

import os


def evaluation_key():
    key = os.environ.get("QWEN_EVAL_API_KEY", "").strip()
    if not key or key.startswith("$") or key in (os.environ.get("QWEN_API_KEY"), os.environ.get("QWEN_DEV_API_KEY")):
        raise ValueError("真实评测需要独立的 QWEN_EVAL_API_KEY")
    return key


def evaluation_config(config, *, offline=False):
    """只替换百炼服务端密钥引用，保留评测配置显式指定的独立接口。"""
    for group, interfaces in config["llm_service"].items():
        if not group.startswith("available_") or not isinstance(interfaces, dict):
            continue
        for interface in interfaces.values():
            if isinstance(interface, dict) and interface.get("api_key") in (
                "$QWEN_API_KEY",
                "${QWEN_API_KEY}",
                "$QWEN_DEV_API_KEY",
                "${QWEN_DEV_API_KEY}",
            ):
                interface["api_key"] = "offline-capacity-probe" if offline else "$QWEN_EVAL_API_KEY"
    return config


def require_probe_key(interface):
    key = interface.get("api_key")
    if (
        not isinstance(key, str)
        or not key.strip()
        or key.startswith("$")
        or key.strip()
        in (
            os.environ.get("QWEN_API_KEY"),
            os.environ.get("QWEN_DEV_API_KEY"),
        )
    ):
        raise ValueError("真实评测需要独立的 QWEN_EVAL_API_KEY")
