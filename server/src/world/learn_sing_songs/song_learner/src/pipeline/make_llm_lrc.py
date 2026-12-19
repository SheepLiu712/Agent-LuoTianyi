#!/usr/bin/env python
# coding: utf-8

import argparse
import asyncio
import json
import sys
import time
from pathlib import Path

SERVER_ROOT = Path(__file__).resolve().parents[6]
if str(SERVER_ROOT) not in sys.path:
    sys.path.insert(0, str(SERVER_ROOT))
from src.domain.model_call import ModelCall  # noqa: E402
from src.utils.server_paths import resolve_server_path  # noqa: E402

DEFAULT_PROMPT = resolve_server_path("res/agent/prompts/song_segmentation_prompt.json")


def read_text_auto(path: Path) -> str:
    for encoding in ("utf-8", "utf-8-sig", "gb18030", "cp936"):
        try:
            return path.read_text(encoding=encoding)
        except UnicodeDecodeError:
            continue
    return path.read_text(encoding="utf-8", errors="ignore")


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="将 <歌名>.clear.lrc 输入 LLM，生成 <歌名>.llm.lrc")
    parser.add_argument(
        "--song_dir",
        required=True,
        help="歌曲目录，目录中应包含 <歌名>.clear.lrc",
    )
    parser.add_argument(
        "--prompt_json",
        default=str(DEFAULT_PROMPT),
        help="Prompt 配置文件路径，默认发布资源中的 agent/prompts/song_segmentation_prompt.json",
    )
    return parser.parse_args()


def ensure_exists(path: Path, desc: str) -> None:
    if not path.exists() or not path.is_file():
        raise FileNotFoundError(f"{desc}不存在: {path}")


def load_prompt_template(prompt_json_path: Path) -> str:
    raw = read_text_auto(prompt_json_path)
    payload = json.loads(raw)
    prompt = payload.get("prompt")
    if not isinstance(prompt, str) or not prompt.strip():
        raise ValueError(f"prompt 字段缺失或为空: {prompt_json_path}")
    if "{{ lyrics }}" not in prompt:
        raise ValueError("prompt 中未包含占位符 {{ lyrics }}")
    return prompt


def segmentation_config(config: dict) -> dict:
    return config.get(
        "llm_module",
        {
            "llm": {"name": "qwen3.8-flash", "enable_thinking": True},
            "prompt_name": "song_segmentation_prompt",
        },
    )


def register_segmentation(service, config: dict, character_id: str, prompt_file: Path):
    module = segmentation_config(config)
    # 曲库资源沿用独立的 prompt 字段。按角色加载，避免自定义文件覆盖其他角色。
    name = f"{character_id}_{module['prompt_name']}"
    service.prompt_manager.add_template_from_json(
        {"name": name, "messages": [{"role": "user", "template": load_prompt_template(prompt_file)}]}
    )
    return service.register_llm_module(f"{character_id}_song_segmentation", {**module, "prompt_name": name})


def standalone_module(prompt_file: Path):
    from src.infrastructure.models.service import LLMService
    from src.utils.helpers import load_config
    from src.utils.server_paths import ServerPaths

    paths = ServerPaths.from_environment()
    config = paths.resolve_config(load_config(str(paths.config_dir / "config.json")))
    learner = config["world"]["auto_song_learner"]
    name = segmentation_config(learner)["llm"]["name"]
    # 独立工具不启动与学歌无关的决策、语音等服务。
    interface = config["llm_service"]["available_llms"][name]
    service = LLMService({"available_llms": {name: interface}})
    return register_segmentation(service, learner, "cli", prompt_file)


def generate_llm_lrc(
    song_dir: Path, prompt_json: Path = DEFAULT_PROMPT, *, module=None, deadline: float | None = None
) -> Path:
    song_dir = Path(song_dir).expanduser().resolve()
    if not song_dir.exists() or not song_dir.is_dir():
        raise NotADirectoryError(f"歌曲目录不存在或不是目录: {song_dir}")

    song_name = song_dir.name
    clear_lrc_path = song_dir / f"{song_name}.clear.lrc"
    out_path = song_dir / f"{song_name}.llm.lrc"
    ensure_exists(clear_lrc_path, "clear歌词文件")

    clear_lyrics = read_text_auto(clear_lrc_path).strip()
    if not clear_lyrics:
        raise ValueError(f"clear歌词为空: {clear_lrc_path}")

    if module is None:
        module = standalone_module(Path(prompt_json).expanduser().resolve())

    call = ModelCall.task()

    async def generate() -> str:
        if deadline is None:
            return await module.generate_response(call=call, lyrics=clear_lyrics)
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise asyncio.TimeoutError
        return await asyncio.wait_for(module.generate_response(call=call, lyrics=clear_lyrics), timeout=remaining)

    llm_text = asyncio.run(generate()).strip()
    # 同步供应商请求可能在取消之后才返回，不让迟到的结果进入断点。
    if deadline is not None and time.monotonic() >= deadline:
        raise asyncio.TimeoutError
    if not llm_text:
        raise ValueError("歌词分段模型返回空内容")

    out_path.write_text(llm_text + "\n", encoding="utf-8")
    print(f"[INFO] 输入歌词行数: {len(clear_lyrics.splitlines())}")
    print(f"[SUCCESS] 已生成: {out_path}")
    return out_path


def main() -> None:
    args = parse_args()

    generate_llm_lrc(
        song_dir=Path(args.song_dir),
        prompt_json=Path(args.prompt_json),
    )


if __name__ == "__main__":
    main()
