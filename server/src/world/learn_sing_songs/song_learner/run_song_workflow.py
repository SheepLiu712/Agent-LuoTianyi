#!/usr/bin/env python
# coding: utf-8

import argparse
from importlib import import_module
import os
import shutil
import sys
import tempfile
import traceback
from pathlib import Path


PROJECT_ROOT = Path(__file__).resolve().parent
# `run_song_workflow.py` 位于
#   server/src/world/learn_sing_songs/song_learner/run_song_workflow.py
# 需要把 SERVER_ROOT 指向仓库内的 `server` 目录（上溯 3 级），
# 之前使用 parents[4] 多退了一层，导致 ROOT 指向了上一级目录。
SERVER_ROOT = PROJECT_ROOT.parents[3]
SRC_DIR = PROJECT_ROOT / "src"
if str(SERVER_ROOT) not in sys.path:
    sys.path.insert(0, str(SERVER_ROOT))
if str(SRC_DIR) not in sys.path:
    sys.path.insert(0, str(SRC_DIR))

from src.utils.server_paths import resolve_server_path

if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
if hasattr(sys.stderr, "reconfigure"):
    sys.stderr.reconfigure(encoding="utf-8", errors="replace")

OUTPUTS_DIR = Path(
    os.environ.get("TEST_SONGS_DIR", Path.cwd() / "outputs" / "songs")
)
RESOURCE_ROOT = Path(os.environ.get("SONGLEARNER_RESOURCE_DIR") or resolve_server_path("res/song_learner"))

download_qq_song = import_module("pipeline.download_qq_song")
workflow_status = import_module("pipeline.workflow_status")

download_song_and_lyric = download_qq_song.download_song_and_lyric
WorkflowStatus = workflow_status.WorkflowStatus


def clean_audio_file(*args, **kwargs):
    """仅在真正执行重型音频步骤时加载 PyTorch 分离流水线。"""
    workflow = import_module("pipeline.clean_music_workflow")
    return workflow.clean_audio_file(*args, **kwargs)


def generate_boundary_inst(*args, **kwargs):
    workflow = import_module("pipeline.msaf_segment_boundaries")
    return workflow.generate_boundary_inst(*args, **kwargs)


def generate_clear_lrc(*args, **kwargs):
    workflow = import_module("pipeline.make_clear_lrc")
    return workflow.generate_clear_lrc(*args, **kwargs)


def generate_llm_lrc(*args, **kwargs):
    workflow = import_module("pipeline.make_llm_lrc")
    return workflow.generate_llm_lrc(*args, **kwargs)


def generate_song_json(*args, **kwargs):
    workflow = import_module("pipeline.make_song_json")
    return workflow.generate_song_json(*args, **kwargs)

ERROR_CODE_TABLE = {
    10: ("SL010", "startup", "参数、路径或工作流状态初始化失败"),
    20: ("SL020", "download_song", "下载歌曲或歌词失败"),
    21: ("SL021", "qq_credential", "QQ 音乐 credential 缺失、无效或已过期"),
    30: ("SL030", "normalize_download", "下载结果目录或文件归一化失败"),
    40: ("SL040", "clean_audio", "音频清洗、人声分离或降噪失败"),
    50: ("SL050", "generate_boundary", "MSAF 边界生成失败"),
    60: ("SL060", "generate_clear_lrc", "clear.lrc 生成失败"),
    70: ("SL070", "generate_llm_lrc", "LLM 歌词分段生成失败"),
    80: ("SL080", "generate_song_json", "最终歌曲 JSON 生成失败"),
    90: ("SL090", "validate_output_files", "最终输出文件校验失败"),
    99: ("SL099", "unexpected", "未分类异常"),
}


class SongWorkflowError(Exception):
    def __init__(self, exit_code: int, step: str, message: str) -> None:
        super().__init__(message)
        self.exit_code = exit_code
        self.error_code = ERROR_CODE_TABLE.get(exit_code, ("SL099", step, ""))[0]
        self.step = step


def raise_step_error(exit_code: int, step: str, exc: Exception) -> None:
    raise SongWorkflowError(exit_code, step, str(exc)) from exc


def format_error_message(message: str) -> str:
    return " ".join(str(message or "").split())


def print_workflow_error(error: SongWorkflowError) -> None:
    print(
        "[SONGLEARNER_ERROR] "
        f"code={error.error_code} exit_code={error.exit_code} "
        f"step={error.step} message={format_error_message(str(error))}",
        file=sys.stderr,
    )
    cause = error.__cause__
    if cause is not None:
        traceback.print_exception(type(cause), cause, cause.__traceback__, file=sys.stderr)


def safe_name(name: str) -> str:
    bad_chars = '<>:"/\\|?*\n\r\t'
    cleaned = "".join("_" if c in bad_chars else c for c in name)
    cleaned = " ".join(cleaned.split())
    cleaned = cleaned.strip().rstrip(".").strip()
    return cleaned

def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="一键执行歌曲处理工作流（仅需歌曲名）。")
    parser.add_argument(
        "--prompt_json", default=str(resolve_server_path("res/agent/prompts/song_segmentation_prompt.json"))
    )
    parser.add_argument("--defer_segmentation", action="store_true", help="交由服务端完成歌词分段")
    parser.add_argument("song_name", help="歌曲名，例如：万古生香")
    parser.add_argument(
        "--output_dir",
        type=str,
        default=str(OUTPUTS_DIR),
        help="歌曲输出根目录，默认读取 TEST_SONGS_DIR 或当前目录下 outputs/songs。",
    )
    parser.add_argument(
        "--resource_root",
        type=str,
        default=str(RESOURCE_ROOT),
        help="Songlearner 资源目录，默认读取 SONGLEARNER_RESOURCE_DIR 或 res/song_learner。",
    )
    parser.add_argument(
        "--credential_file",
        type=str,
        default=str(download_qq_song.default_credential_file()),
        help="QQ 音乐凭证路径，默认读取 SONGLEARNER_QQ_CREDENTIAL_FILE 或实例配置目录中的 qq_music_credential.json。",
    )
    parser.add_argument(
        "--no_auto_login",
        action="store_true",
        help="下载受限歌曲时不在子进程内触发扫码登录，credential 无效则直接失败。",
    )
    parser.add_argument(
        "--character_name",
        dest="singer_name",
        type=str,
        default=None,
        help="兼容旧参数：下载时使用的歌手名，默认为 '洛天依'",
    )
    parser.add_argument(
        "--singer_name",
        dest="singer_name",
        type=str,
        help="下载时使用的歌手名，默认继承 --character_name 或 '洛天依'",
    )
    args = parser.parse_args()
    if not args.singer_name:
        args.singer_name = "洛天依"
    return args


def ensure_file(path: Path, desc: str) -> None:
    if not path.exists() or not path.is_file():
        raise FileNotFoundError(f"{desc}不存在: {path}")


def find_first(folder: Path, pattern: str) -> Path:
    matches = sorted(folder.glob(pattern))
    if not matches:
        raise FileNotFoundError(f"在目录 {folder} 中未找到: {pattern}")
    return matches[0]


def normalize_song_filename_set(names: set[str], song_name: str) -> set[str]:
    normalized = set()
    for name in names:
        normalized.add(name.replace(song_name, "{song}"))
    return normalized


def sync_output_file_set(target_song_dir: Path, reference_song_dir: Path) -> None:
    target_song_name = target_song_dir.name
    reference_song_name = reference_song_dir.name

    target_names = {p.name for p in target_song_dir.iterdir() if p.is_file()}
    ref_names = {p.name for p in reference_song_dir.iterdir() if p.is_file()}

    # 兼容历史目录：当前流程不再生成 boundary_origin.txt，如参考目录存在则补齐占位文件。
    if "boundary_origin.txt" in ref_names and "boundary_origin.txt" not in target_names:
        inst = target_song_dir / "boundary_inst.txt"
        ensure_file(inst, "boundary_inst")
        shutil.copy2(inst, target_song_dir / "boundary_origin.txt")
        target_names.add("boundary_origin.txt")
        print("[INFO] 已补齐兼容文件: boundary_origin.txt")

    target_names = {p.name for p in target_song_dir.iterdir() if p.is_file()}
    target_norm = normalize_song_filename_set(target_names, target_song_name)
    ref_norm = normalize_song_filename_set(ref_names, reference_song_name)

    if target_norm != ref_norm:
        missing = sorted(ref_norm - target_norm)
        extra = sorted(target_norm - ref_norm)
        raise RuntimeError(
            "输出文件集合与参考目录不一致。"
            f" 缺少: {missing if missing else '无'};"
            f" 多出: {extra if extra else '无'}"
        )


def move_downloaded_file(path: Path, target_dir: Path) -> Path:
    if not path.exists():
        matches = sorted(path.parent.glob(f"*{path.suffix}"))
        if len(matches) == 1:
            path = matches[0]
        else:
            raise FileNotFoundError(f"下载文件不存在: {path}")
    target_dir.mkdir(parents=True, exist_ok=True)
    target = target_dir / f"{safe_name(path.stem)}{path.suffix}"
    if path.resolve() == target.resolve():
        return path
    if target.exists():
        target.unlink()
    shutil.move(str(path), str(target))
    return target


def validate_output_files(target_song_dir: Path, song_name: str) -> None:
    required_names = [
        f"{song_name}.mp3",
        f"{song_name}.lrc",
        f"{song_name}.cleaned.mp3",
        f"{song_name}.inst.mp3",
        "boundary_inst.txt",
        f"{song_name}.clear.lrc",
        f"{song_name}.llm.lrc",
        f"{song_name}.json",
    ]
    missing = [name for name in required_names if not (target_song_dir / name).is_file()]
    if missing:
        raise RuntimeError(f"输出文件缺失: {missing}")

    # 兼容历史歌曲目录结构：旧资源中存在 boundary_origin.txt。
    boundary_origin = target_song_dir / "boundary_origin.txt"
    if not boundary_origin.exists():
        shutil.copy2(target_song_dir / "boundary_inst.txt", boundary_origin)
        print("[INFO] 已补齐兼容文件: boundary_origin.txt")


def main() -> None:
    args = parse_args()

    project_root: Path = SERVER_ROOT
    outputs_dir: Path = Path(args.output_dir).expanduser().resolve()
    resource_root: Path = Path(args.resource_root).expanduser().resolve()
    credential_file = Path(args.credential_file or download_qq_song.default_credential_file()).expanduser().resolve()

    song_name = safe_name(args.song_name)
    if not song_name:
        raise SongWorkflowError(10, "startup", "song_name 不能为空")

    temporary_download_dir = None
    status = None
    try:
        target_song_dir: Path = outputs_dir / song_name
        if target_song_dir.exists():
            # 已有目录直接读取状态，从上次中断的步骤继续。
            download_output_dir = outputs_dir
            status = WorkflowStatus(target_song_dir)
            status.print_status()
        else:
            # 首次下载先放入临时目录，下载失败时由 TemporaryDirectory 自动清理。
            outputs_dir.mkdir(parents=True, exist_ok=True)
            temporary_download_dir = tempfile.TemporaryDirectory(
                prefix=f".{song_name}.",
                dir=outputs_dir,
            )
            download_output_dir = Path(temporary_download_dir.name)
    except Exception as exc:
        raise_step_error(10, "startup", exc)

    # Step 1: 下载 QQ 音乐音频与歌词。
    try:
        try:
            if status is not None and status.is_completed("download_song"):
                print("[SKIP] 步骤 download_song 已完成，跳过")
                safe_song_name = song_name
                downloaded_mp3 = find_first(target_song_dir, "*.mp3")
                downloaded_lrc = find_first(target_song_dir, "*.lrc")
            else:
                print("[PROCESS] 正在执行步骤: download_song - 下载歌曲和歌词")
                safe_song_name, downloaded_mp3, downloaded_lrc = download_song_and_lyric(
                    song_name=song_name,
                    singer_name=args.singer_name,
                    output_dir=download_output_dir,
                    credential_file=credential_file,
                    no_auto_login=args.no_auto_login,
                )
                if song_name != safe_song_name:
                    print(f"[REDIRECT] requested_song_name={song_name} actual_song_name={safe_song_name}")
        except download_qq_song.SongNotFound as exc:
            print(f"[SONGLEARNER_STOP] {format_error_message(str(exc))}")
            return
        except Exception as exc:
            if isinstance(exc, download_qq_song.QQMusicCredentialError):
                raise_step_error(21, "qq_credential", exc)
            raise_step_error(20, "download_song", exc)

        try:
            if temporary_download_dir is not None:
                # 下载成功后，才按下载接口返回的歌名创建正式目录并搬入文件。
                target_song_dir = outputs_dir / safe_song_name
                target_song_dir.mkdir(parents=True, exist_ok=True)
                downloaded_mp3 = move_downloaded_file(downloaded_mp3, target_song_dir)
                downloaded_lrc = move_downloaded_file(downloaded_lrc, target_song_dir)
                status = WorkflowStatus(target_song_dir)
            elif song_name != safe_song_name:
                # 重命名文件夹以匹配安全的文件名（如果下载的文件名与输入的歌曲名不同）。
                print(f"[INFO] 输入歌曲名 '{song_name}' 与下载文件名 '{safe_song_name}' 不同，正在调整目录结构以匹配安全文件名。")
                new_target_song_dir = outputs_dir / safe_song_name
                downloaded_mp3 = move_downloaded_file(downloaded_mp3, new_target_song_dir)
                downloaded_lrc = move_downloaded_file(downloaded_lrc, new_target_song_dir)
                # 删除target_song_dir下的其他文件（如果有的话），保持目录干净。
                for item in target_song_dir.iterdir():
                    if item.is_file():
                        item.unlink()
                # 删除target_song_dir目录（如果是空的），保持目录结构干净。
                try:
                    target_song_dir.rmdir()
                except OSError:
                    pass
                target_song_dir = new_target_song_dir
                status = WorkflowStatus(target_song_dir)

            status.mark_completed("download_song")
        except Exception as exc:
            raise_step_error(30, "normalize_download", exc)
    finally:
        if temporary_download_dir is not None:
            temporary_download_dir.cleanup()

    # 统一整理到 outputs/<歌名>/ 并固定命名。
    target_cleaned = target_song_dir / f"{safe_song_name}.cleaned.mp3"
    target_inst = target_song_dir / f"{safe_song_name}.inst.mp3"


    # Step 2: 清洗（人声分离+降噪），生成 cleaned / inst。
    try:
        if status.is_completed("clean_audio"):
            print("[SKIP] 步骤 clean_audio 已完成，跳过")
        else:
            print("[PROCESS] 正在执行步骤: clean_audio - 清洗音频（人声分离+降噪）")
            cleaned_tmp, inst_tmp = clean_audio_file(
                project_root=project_root,
                input_file=downloaded_mp3,
                output_dir=target_song_dir,
                final_stem_name=safe_song_name,
                stage1_config=str(resource_root / "msst/configs/model_bs_roformer_ep_317_sdr_12.9755.yaml"),
                stage1_ckpt=str(resource_root / "msst/pretrain/model_bs_roformer_ep_317_sdr_12.9755.ckpt"),
                stage2_config=str(resource_root / "msst/configs/model_mel_band_roformer_denoise.yaml"),
                stage2_ckpt=str(resource_root / "msst/pretrain/dereverb_mel_band_roformer_anvuew_sdr_19.1729.ckpt"),
            )
            ensure_file(cleaned_tmp, "清洗后音频")
            ensure_file(inst_tmp, "伴奏音频")

            if cleaned_tmp.resolve() != target_cleaned.resolve():
                shutil.move(str(cleaned_tmp), str(target_cleaned))
            if inst_tmp.resolve() != target_inst.resolve():
                shutil.move(str(inst_tmp), str(target_inst))
            status.mark_completed("clean_audio")
    except Exception as exc:
        raise_step_error(40, "clean_audio", exc)

    # Step 3: 对伴奏做 MSAF，生成 boundary。
    try:
        if status.is_completed("generate_boundary"):
            print("[SKIP] 步骤 generate_boundary 已完成，跳过")
        else:
            print("[PROCESS] 正在执行步骤: generate_boundary - 生成边界信息（MSAF）")
            generate_boundary_inst(target_song_dir)
            status.mark_completed("generate_boundary")
    except Exception as exc:
        raise_step_error(50, "generate_boundary", exc)

    # Step 4: 基于 boundary 生成 clear.lrc。
    try:
        if status.is_completed("generate_clear_lrc"):
            print("[SKIP] 步骤 generate_clear_lrc 已完成，跳过")
        else:
            print("[PROCESS] 正在执行步骤: generate_clear_lrc - 生成清晰歌词（clear.lrc）")
            generate_clear_lrc(target_song_dir)
            status.mark_completed("generate_clear_lrc")
    except Exception as exc:
        raise_step_error(60, "generate_clear_lrc", exc)

    if args.defer_segmentation and not status.is_completed("generate_llm_lrc"):
        print(f"[SEGMENT] {safe_song_name}")
        return

    # Step 5: clear.lrc -> llm.lrc。
    try:
        if status.is_completed("generate_llm_lrc"):
            print("[SKIP] 步骤 generate_llm_lrc 已完成，跳过")
        else:
            print("[PROCESS] 正在执行步骤: generate_llm_lrc - 生成LLM歌词（llm.lrc）")
            generate_llm_lrc(target_song_dir, prompt_json=Path(args.prompt_json).expanduser().resolve())
            status.mark_completed("generate_llm_lrc")
    except Exception as exc:
        raise_step_error(70, "generate_llm_lrc", exc)

    # Step 6: llm.lrc + 原始 lrc -> 最终 json。
    try:
        if status.is_completed("generate_song_json"):
            print("[SKIP] 步骤 generate_song_json 已完成，跳过")
        else:
            print("[PROCESS] 正在执行步骤: generate_song_json - 生成最终JSON文件")
            generate_song_json(target_song_dir)
            status.mark_completed("generate_song_json")
    except Exception as exc:
        raise_step_error(80, "generate_song_json", exc)

    # Step 7: 校验输出文件集合。
    try:
        if status.is_completed("sync_output_files"):
            print("[SKIP] 步骤 sync_output_files 已完成，跳过")
        else:
            print("[PROCESS] 正在执行步骤: sync_output_files - 校验输出文件集合")
            validate_output_files(target_song_dir=target_song_dir, song_name=safe_song_name)
            status.mark_completed("sync_output_files")
    except Exception as exc:
        raise_step_error(90, "validate_output_files", exc)

    status.print_status()
    print("[SUCCESS] 全流程已完成")
    print(f"[RESULT] song_name: {safe_song_name}")
    print(f"[RESULT] 输出目录: {target_song_dir}")


if __name__ == "__main__":
    try:
        main()
    except SongWorkflowError as exc:
        print_workflow_error(exc)
        sys.exit(exc.exit_code)
    except Exception as exc:
        error = SongWorkflowError(99, "unexpected", str(exc))
        error.__cause__ = exc
        print_workflow_error(error)
        sys.exit(error.exit_code)
