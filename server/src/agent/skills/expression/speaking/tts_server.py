import atexit
import gc
import io
import logging
import multiprocessing
import os
import sys
import threading
import time
import traceback
from contextlib import contextmanager
from importlib.metadata import version
from multiprocessing.queues import Queue as MPQueue
from multiprocessing.synchronize import Event as MPEvent
from queue import Empty
from typing import Any, Dict, Generator, Optional
from uuid import uuid4

import yaml

from src.infrastructure.observability.call_reply_timing import record_tts_worker_event
from src.infrastructure.observability.tts_metrics import (
    drain_worker_metrics,
    emit_worker_metric,
    mark_tts,
    tts_request_id,
)
from src.utils.logger import get_logger
from src.utils.server_paths import resolve_server_path
from src.utils.startup_timing import record_phase, startup_phase

from .call_pcm import normalize_clip_to_pcm16_mono
from .errors import TTSStreamCancelled
from .gsv_languages import configure_chinese_language_labels


def _build_absolute_path(path_value: Optional[str]) -> Optional[str]:
    if not path_value:
        return None
    if os.path.isabs(path_value):
        return path_value
    return str(resolve_server_path(path_value))


def _extract_model_paths_from_yaml(config_path: str) -> Dict[str, Any]:
    with open(config_path, "r", encoding="utf-8") as f:
        data = yaml.safe_load(f) or {}

    custom = data.get("custom", {}) if isinstance(data, dict) else {}
    gpt_path = _build_absolute_path(custom.get("t2s_weights_path"))
    sovits_path = _build_absolute_path(custom.get("vits_weights_path"))

    return {
        "gpt_model_path": gpt_path,
        "sovits_model_path": sovits_path,
        "device": custom.get("device"),
        "is_half": custom.get("is_half"),
        "pretrained_models_path": _build_absolute_path(custom.get("pretrained_models_path")),
    }


def _audio_to_wav_bytes(audio_data, samplerate: int) -> bytes:
    import soundfile as sf

    buffer = io.BytesIO()
    sf.write(buffer, audio_data, samplerate, format="WAV", subtype="PCM_16")
    return buffer.getvalue()


def _strip_wav_header(wav_bytes: bytes) -> bytes:
    # Parse RIFF/WAV chunks and return only the payload of the data chunk.
    if len(wav_bytes) < 12:
        return wav_bytes
    if wav_bytes[:4] != b"RIFF" or wav_bytes[8:12] != b"WAVE":
        return wav_bytes

    offset = 12
    total = len(wav_bytes)
    while offset + 8 <= total:
        chunk_id = wav_bytes[offset : offset + 4]
        chunk_size = int.from_bytes(wav_bytes[offset + 4 : offset + 8], "little", signed=False)
        data_start = offset + 8
        data_end = data_start + chunk_size
        if data_end > total:
            return wav_bytes
        if chunk_id == b"data":
            return wav_bytes[data_start:data_end]
        # WAV chunks are word-aligned.
        offset = data_end + (chunk_size % 2)

    return wav_bytes


def _make_wav_chunk_streamable(wav_bytes: bytes) -> bytes:
    # Mark RIFF and data chunk sizes as unknown (0xFFFFFFFF), so appended PCM bytes
    # can still be read as one continuous WAV stream after direct concatenation.
    if len(wav_bytes) < 12:
        return wav_bytes
    if wav_bytes[:4] != b"RIFF" or wav_bytes[8:12] != b"WAVE":
        return wav_bytes

    patched = bytearray(wav_bytes)
    patched[4:8] = (0xFFFFFFFF).to_bytes(4, "little", signed=False)

    offset = 12
    total = len(patched)
    while offset + 8 <= total:
        chunk_id = patched[offset : offset + 4]
        chunk_size = int.from_bytes(patched[offset + 4 : offset + 8], "little", signed=False)
        data_start = offset + 8
        data_end = data_start + chunk_size
        if data_end > total:
            return bytes(patched)
        if chunk_id == b"data":
            patched[offset + 4 : offset + 8] = (0xFFFFFFFF).to_bytes(4, "little", signed=False)
            break
        offset = data_end + (chunk_size % 2)

    return bytes(patched)


def _silence_worker_output() -> Any:
    logging.disable(logging.INFO)
    devnull = open(os.devnull, "w", encoding="utf-8", errors="ignore")
    sys.stdout = devnull
    sys.stderr = devnull
    return devnull


def _release_worker_startup_memory() -> None:
    gc.collect()
    try:
        import torch

        if torch.cuda.is_available():
            torch.cuda.empty_cache()
    except Exception:
        pass

    if os.name == "nt":
        try:
            import ctypes

            ctypes.windll.psapi.EmptyWorkingSet(ctypes.windll.kernel32.GetCurrentProcess())
        except Exception:
            pass


# Reviewed exception: this process entry point owns the worker protocol and its
# complete startup/request/shutdown state machine.
def _run_gsv_worker(  # noqa: C901
    config_path: str,
    request_queue: MPQueue,
    response_queue: MPQueue,
    ready_event: MPEvent,
    stop_event: MPEvent,
    suppress_output: bool,
    trim_startup_memory: bool,
    metrics_queue=None,
    ready_deadline: float | None = None,
    ready_time=None,
):
    devnull = _silence_worker_output() if suppress_output else None
    logger = get_logger("TTSServerWorker")
    try:
        import pathlib

        from gsv_tts import TTS
        from gsv_tts.LangSegment import LangSegment

        configure_chinese_language_labels(LangSegment)

        if version("torch").partition("+")[0] == "2.8.0" and version("gsv-tts-lite") in {"0.4.6", "0.4.7"}:
            from gsv_tts import Config
            from gsv_tts.GPT_SoVITS.GPT import t2s_model
            from torch.nn.attention import SDPBackend

            # PyTorch 2.8.0 excludes cuDNN for single-token decoding even
            # when gsv's square attention probe selected it successfully.
            if Config.SDPBACKEND == SDPBackend.CUDNN_ATTENTION:
                backends = [SDPBackend.CUDNN_ATTENTION, SDPBackend.EFFICIENT_ATTENTION, SDPBackend.MATH]
                Config.SDPBACKEND = backends
                t2s_model.SDPBACKEND = backends

        model_config = _extract_model_paths_from_yaml(config_path)
        tts = TTS(
            device=model_config.get("device"),
            dtype="float16" if model_config.get("is_half") else "float32",
            models_dir=pathlib.Path.cwd() / model_config.get("pretrained_models_path"),
            use_bert=True,
        )

        gpt_model_path = model_config.get("gpt_model_path")
        sovits_model_path = model_config.get("sovits_model_path")

        if gpt_model_path:
            tts.load_gpt_model(gpt_model_path)
            logger.info(f"Preloaded GPT model: {gpt_model_path}")
        else:
            tts.load_gpt_model()
            logger.info("Preloaded default GPT model")

        if sovits_model_path:
            tts.load_sovits_model(sovits_model_path)
            logger.info(f"Preloaded SoVITS model: {sovits_model_path}")
        else:
            tts.load_sovits_model()
            logger.info("Preloaded default SoVITS model")

        if trim_startup_memory:
            _release_worker_startup_memory()

        if ready_deadline is not None and time.monotonic() > ready_deadline:
            raise TimeoutError("gsv_tts worker exceeded its startup deadline")
        if ready_time is not None:
            ready_time.value = time.monotonic()
        ready_event.set()
        logger.info("gsv_tts worker is ready")

        while not stop_event.is_set():
            try:
                message = request_queue.get(timeout=0.2)
            except Empty:
                continue
            except (EOFError, OSError):
                # Parent process closed queue handle (common during Ctrl+C shutdown on Windows).
                logger.info("gsv_tts worker request queue closed, exiting worker loop")
                break
            except KeyboardInterrupt:
                logger.info("gsv_tts worker interrupted, exiting worker loop")
                break

            command = message.get("command")
            request_id = message.get("request_id")

            if command == "shutdown":
                break

            if command == "health_check":
                response_queue.put({"request_id": request_id, "ok": True, "message": "ready"})
                continue

            emit_worker_metric(metrics_queue, message, "worker_started")
            if command != "synthesize":
                if command in {"stream_synthesize", "stream_synthesize_call_pcm"}:
                    try:
                        spk_audio_path = message["spk_audio_path"]
                        prompt_audio_path = message["prompt_audio_path"]
                        prompt_audio_text = message["prompt_audio_text"]
                        text = message["text"]

                        is_first_chunk = True
                        first_call_packet = True
                        if command == "stream_synthesize_call_pcm":
                            response_queue.put(
                                {
                                    "request_id": request_id,
                                    "ok": True,
                                    "tts_phase": "started",
                                    "monotonic_ns": time.monotonic_ns(),
                                }
                            )
                        for clip in tts.infer_stream(
                            spk_audio_path=spk_audio_path,
                            prompt_audio_path=prompt_audio_path,
                            prompt_audio_text=prompt_audio_text,
                            text=text,
                        ):
                            if stop_event.is_set():
                                break
                            if command == "stream_synthesize_call_pcm":
                                chunk_bytes = normalize_clip_to_pcm16_mono(clip.audio_data, clip.samplerate)
                            else:
                                chunk_bytes = _audio_to_wav_bytes(clip.audio_data, clip.samplerate)
                                if not is_first_chunk:
                                    chunk_bytes = _strip_wav_header(chunk_bytes)
                                else:
                                    chunk_bytes = _make_wav_chunk_streamable(chunk_bytes)
                                    is_first_chunk = False

                            if first_call_packet and chunk_bytes:
                                emit_worker_metric(metrics_queue, message, "first_audio")
                            response_queue.put(
                                {
                                    "request_id": request_id,
                                    "ok": True,
                                    "audio_bytes": chunk_bytes,
                                    "is_final": False,
                                    **(
                                        {"tts_phase": "synthesized", "monotonic_ns": time.monotonic_ns()}
                                        if command == "stream_synthesize_call_pcm" and first_call_packet and chunk_bytes
                                        else {}
                                    ),
                                }
                            )
                            if chunk_bytes:
                                first_call_packet = False

                        response_queue.put(
                            {
                                "request_id": request_id,
                                "ok": True,
                                "is_final": True,
                                **(
                                    {"tts_phase": "finished", "monotonic_ns": time.monotonic_ns()}
                                    if command == "stream_synthesize_call_pcm"
                                    else {}
                                ),
                            }
                        )
                    except Exception as e:
                        response_queue.put(
                            {
                                "request_id": request_id,
                                "ok": False,
                                "error": str(e),
                                "traceback": traceback.format_exc(),
                                "is_final": True,
                            }
                        )
                    finally:
                        emit_worker_metric(metrics_queue, message, "worker_finished")
                    continue

                response_queue.put(
                    {
                        "request_id": request_id,
                        "ok": False,
                        "error": f"Unknown command: {command}",
                    }
                )
                continue

            try:
                spk_audio_path = message["spk_audio_path"]
                prompt_audio_path = message["prompt_audio_path"]
                prompt_audio_text = message["prompt_audio_text"]
                text = message["text"]

                clip = tts.infer(
                    spk_audio_path=spk_audio_path,
                    prompt_audio_path=prompt_audio_path,
                    prompt_audio_text=prompt_audio_text,
                    text=text,
                )
                wav_bytes = _audio_to_wav_bytes(clip.audio_data, clip.samplerate)
                if wav_bytes:
                    emit_worker_metric(metrics_queue, message, "first_audio")

                response_queue.put(
                    {
                        "request_id": request_id,
                        "ok": True,
                        "audio_bytes": wav_bytes,
                        "audio_len_s": clip.audio_len_s,
                    }
                )
            except Exception as e:
                response_queue.put(
                    {
                        "request_id": request_id,
                        "ok": False,
                        "error": str(e),
                        "traceback": traceback.format_exc(),
                    }
                )
            finally:
                emit_worker_metric(metrics_queue, message, "worker_finished")
    except KeyboardInterrupt:
        logger.info("gsv_tts worker received KeyboardInterrupt, shutting down")
    except BaseException:
        try:
            response_queue.put(
                {
                    "request_id": "__boot__",
                    "ok": False,
                    "error": "Failed to boot gsv_tts worker",
                    "traceback": traceback.format_exc(),
                }
            )
        except Exception:
            pass
        stop_event.set()
        ready_event.set()
    finally:
        if devnull is not None:
            devnull.close()
        stop_event.set()


class TTSServer:
    """
    Manages the lifecycle of a dedicated gsv_tts worker process.
    """

    def __init__(
        self,
        config_path: str,
        timeout: int = 600,
        suppress_worker_output: bool = True,
        trim_startup_memory: bool = True,
    ):
        self.config_path = config_path
        self.timeout = timeout
        self._ready_deadline: float | None = None
        self.suppress_worker_output = suppress_worker_output
        self.quiet_logs = suppress_worker_output
        self.trim_startup_memory = trim_startup_memory
        self.logger = get_logger("TTSServer")
        self.server_process: Optional[multiprocessing.Process] = None
        self.request_queue: Optional[MPQueue] = None
        self.response_queue: Optional[MPQueue] = None
        self.ready_event: Optional[MPEvent] = None
        self.stop_event: Optional[MPEvent] = None
        self._request_counter = 0
        self.metrics_id = uuid4().hex
        self.metrics_queue = None
        self._metrics_thread = None
        self._synthesize_lock = multiprocessing.Lock()
        self._lifecycle_lock = threading.RLock()
        self._lifecycle_condition = threading.Condition()
        self._active_requests = 0
        self._stopping = False
        self._atexit_registered = False

    def _info(self, message: str) -> None:
        if not self.quiet_logs:
            self.logger.info(message)

    def start(self):
        """Starts the gsv_tts worker process if not already running."""
        self._startup_step(self._start)

    def launch(self) -> None:
        """启动独立进程，调用者必须在开放服务前执行 wait_ready。"""
        self._startup_step(self._launch)

    def wait_ready(self) -> None:
        self._startup_step(self._await_ready)

    def _startup_step(self, step) -> None:
        with self._lifecycle_lock:
            try:
                step()
            except BaseException:
                try:
                    self._stop(force=True)
                except Exception as cleanup_error:
                    self.logger.error(f"Failed to roll back gsv_tts startup: {cleanup_error}")
                raise

    def _start(self) -> None:
        self._launch()
        self._await_ready()

    def _launch(self) -> None:
        if self.server_process and self.server_process.is_alive():
            if self._stopping:
                raise RuntimeError("gsv_tts worker is still stopping")
            self._info("gsv_tts worker is already running")
            return

        with self._lifecycle_condition:
            if self._active_requests:
                raise RuntimeError("Cannot restart gsv_tts while synthesis requests are still active")
            self._stopping = False

        if not os.path.exists(self.config_path):
            self.logger.error(f"Config file not found at {self.config_path}")
            raise FileNotFoundError(f"Config file not found at {self.config_path}")

        self.request_queue = multiprocessing.Queue()
        self.response_queue = multiprocessing.Queue()
        self.metrics_queue = multiprocessing.Queue()
        self.ready_event = multiprocessing.Event()
        self.stop_event = multiprocessing.Event()

        self._info("Starting gsv_tts worker in a separate process...")

        # 父进程可能仍在加载索引，子进程也要在就绪时检查同一截止时间。
        self._ready_time = multiprocessing.RawValue("d", 0.0)
        self._ready_deadline = time.monotonic() + self.timeout
        self.server_process = multiprocessing.Process(
            target=_run_gsv_worker,
            args=(
                self.config_path,
                self.request_queue,
                self.response_queue,
                self.ready_event,
                self.stop_event,
                self.suppress_worker_output,
                self.trim_startup_memory,
                self.metrics_queue,
                self._ready_deadline,
                self._ready_time,
            ),
            daemon=True,
        )
        self.server_process.start()
        self._metrics_thread = threading.Thread(
            target=drain_worker_metrics,
            args=(
                self.metrics_queue,
                self.metrics_id,
                lambda: self.server_process is not None and self.server_process.is_alive(),
            ),
            daemon=True,
            name="tts-metrics",
        )
        self._metrics_thread.start()

        # Ensure cleanup on main process exit without retaining stopped servers.
        if not self._atexit_registered:
            atexit.register(self.stop)
            self._atexit_registered = True

    @startup_phase("tts.wait")
    def _await_ready(self) -> None:
        if self._ready_deadline is None:
            if self.server_process and self.server_process.is_alive() and not self._stopping:
                return
            raise RuntimeError("gsv_tts worker has not been launched")
        remaining = max(0.0, self._ready_deadline - time.monotonic())
        if not self._wait_for_worker_ready(remaining):
            self.logger.error("Failed to start gsv_tts worker.")
            raise RuntimeError("Failed to start gsv_tts worker")
        if self._ready_time.value:
            record_phase("tts.worker", self._ready_deadline - self.timeout, self._ready_time.value)
        self._ready_deadline = None
        self._info("gsv_tts worker started successfully")

    def request_stop(self) -> None:
        """Reject new requests and wake in-flight response waiters."""
        with self._lifecycle_condition:
            self._stopping = True
        if self.stop_event is not None:
            self.stop_event.set()

    def _begin_request(self) -> None:
        with self._lifecycle_condition:
            if self._stopping:
                raise RuntimeError("gsv_tts worker is stopping")
            self._active_requests += 1

    def _end_request(self) -> None:
        with self._lifecycle_condition:
            self._active_requests -= 1
            if self._active_requests == 0:
                self._lifecycle_condition.notify_all()

    def _wait_for_active_requests(self, timeout: float) -> bool:
        deadline = time.monotonic() + timeout
        with self._lifecycle_condition:
            while self._active_requests:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return False
                self._lifecycle_condition.wait(remaining)
            return True

    def stop(self, force: bool = False):
        """Stops the gsv_tts worker process."""
        with self._lifecycle_lock:
            self._stop(force=force)

    # Reviewed exception: process and queue teardown is a single idempotent
    # lifecycle transition whose ordering must remain visible in one place.
    def _stop(self, force: bool = False) -> None:  # noqa: C901
        self.request_stop()
        process = self.server_process

        if process is not None:
            if not force and not self._wait_for_active_requests(timeout=10.0):
                self.logger.warning("Timed out waiting for active gsv_tts requests; forcing worker shutdown")
                force = True

            self._info("Stopping gsv_tts worker...")
            try:
                if self.request_queue is not None and not force:
                    self.request_queue.put({"command": "shutdown", "request_id": "__shutdown__"})
            except Exception:
                pass

            if process.is_alive():
                process.join(timeout=10)
            if process.is_alive():
                self.logger.warning("gsv_tts worker did not exit gracefully, terminating...")
                process.terminate()
                process.join(timeout=5)
            if process.is_alive():
                kill = getattr(process, "kill", None)
                if kill is not None:
                    self.logger.warning("gsv_tts worker survived terminate(), killing...")
                    kill()
                    process.join(timeout=5)
            if process.is_alive():
                raise RuntimeError("gsv_tts worker is still alive after forced shutdown")

            close_process = getattr(process, "close", None)
            if close_process is not None:
                close_process()
            self.server_process = None

        if self.metrics_queue is not None and self._metrics_thread is not None:
            self.metrics_queue.put(None)
            self._metrics_thread.join(timeout=5)
            if self._metrics_thread.is_alive():
                raise RuntimeError("TTS metrics receiver did not stop")
            self._metrics_thread = None
        cleanup_errors: list[str] = []
        for attribute in ("request_queue", "response_queue", "metrics_queue"):
            queue = getattr(self, attribute)
            if queue is None:
                continue
            try:
                queue.close()
                queue.cancel_join_thread()
            except ValueError:
                # multiprocessing.Queue raises ValueError when already closed.
                setattr(self, attribute, None)
            except Exception as error:
                cleanup_errors.append(f"{attribute}: {type(error).__name__}: {error}")
            else:
                setattr(self, attribute, None)

        if cleanup_errors:
            raise RuntimeError("Failed to close gsv_tts queues: " + "; ".join(cleanup_errors))

        self.ready_event = None
        self._ready_deadline = None
        self.stop_event = None
        if self._atexit_registered:
            atexit.unregister(self.stop)
            self._atexit_registered = False
        self._info("gsv_tts worker stopped")

    def synthesize(
        self,
        text: str,
        spk_audio_path: str,
        prompt_audio_path: str,
        prompt_audio_text: str,
        timeout: int = 600,
    ) -> bytes:
        self._begin_request()
        try:
            if not self.server_process or not self.server_process.is_alive():
                raise RuntimeError("gsv_tts worker is not running")

            if not self.request_queue or not self.response_queue:
                raise RuntimeError("gsv_tts worker queues are not initialized")

            with self._synthesize_lock:
                self._request_counter += 1
                request_id = f"req-{self._request_counter}"

                self._submit_request(
                    {
                        "telemetry_id": tts_request_id(),
                        "command": "synthesize",
                        "request_id": request_id,
                        "text": text,
                        "spk_audio_path": spk_audio_path,
                        "prompt_audio_path": prompt_audio_path,
                        "prompt_audio_text": prompt_audio_text,
                    }
                )

                response = self._wait_for_response(request_id=request_id, timeout=timeout)
                if not response.get("ok"):
                    error = response.get("error", "unknown error")
                    tb = response.get("traceback")
                    if tb:
                        self.logger.error(f"gsv_tts synthesize failed: {error}\n{tb}")
                    raise RuntimeError(f"gsv_tts synthesize failed: {error}")
                return response.get("audio_bytes", b"")
        finally:
            self._end_request()

    def stream_synthesize(
        self,
        text: str,
        spk_audio_path: str,
        prompt_audio_path: str,
        prompt_audio_text: str,
        timeout: int = 600,
        cancel_event: threading.Event | None = None,
    ) -> Generator[bytes, None, None]:
        """流式合成字节；cancel_event 中断本次等待，不停止共享工作进程。"""
        self._begin_request()
        try:
            if not self.server_process or not self.server_process.is_alive():
                raise RuntimeError("gsv_tts worker is not running")

            if not self.request_queue or not self.response_queue:
                raise RuntimeError("gsv_tts worker queues are not initialized")

            with self._stream_lock(cancel_event):
                self._request_counter += 1
                request_id = f"req-{self._request_counter}"

                self._submit_request(
                    {
                        "telemetry_id": tts_request_id(),
                        "command": "stream_synthesize",
                        "request_id": request_id,
                        "text": text,
                        "spk_audio_path": spk_audio_path,
                        "prompt_audio_path": prompt_audio_path,
                        "prompt_audio_text": prompt_audio_text,
                    }
                )

                while True:
                    response = self._wait_for_response(
                        request_id=request_id, timeout=timeout, cancel_event=cancel_event
                    )
                    if not response.get("ok"):
                        error = response.get("error", "unknown error")
                        tb = response.get("traceback")
                        if tb:
                            self.logger.error(f"gsv_tts stream synthesize failed: {error}\n{tb}")
                        raise RuntimeError(f"gsv_tts stream synthesize failed: {error}")

                    chunk = response.get("audio_bytes")
                    if chunk:
                        yield chunk

                    if response.get("is_final"):
                        break
        finally:
            self._end_request()

    def stream_synthesize_call_pcm(
        self,
        text: str,
        spk_audio_path: str,
        prompt_audio_path: str,
        prompt_audio_text: str,
        timeout: int = 600,
        cancel_event: threading.Event | None = None,
    ) -> Generator[bytes, None, None]:
        """流式返回 worker 在完整 clip 边界规范化的 24 kHz PCM16 mono。"""
        yield from self._stream_synthesize_command(
            "stream_synthesize_call_pcm",
            text,
            spk_audio_path,
            prompt_audio_path,
            prompt_audio_text,
            timeout,
            cancel_event,
        )

    def _stream_synthesize_command(
        self,
        command: str,
        text: str,
        spk_audio_path: str,
        prompt_audio_path: str,
        prompt_audio_text: str,
        timeout: int,
        cancel_event: threading.Event | None,
    ) -> Generator[bytes, None, None]:
        self._begin_request()
        try:
            if not self.server_process or not self.server_process.is_alive():
                raise RuntimeError("gsv_tts worker is not running")
            if not self.request_queue or not self.response_queue:
                raise RuntimeError("gsv_tts worker queues are not initialized")
            with self._stream_lock(cancel_event):
                self._request_counter += 1
                request_id = f"req-{self._request_counter}"
                self._submit_request(
                    {
                        "telemetry_id": tts_request_id(),
                        "command": command,
                        "request_id": request_id,
                        "text": text,
                        "spk_audio_path": spk_audio_path,
                        "prompt_audio_path": prompt_audio_path,
                        "prompt_audio_text": prompt_audio_text,
                    }
                )
                while True:
                    response = self._wait_for_response(
                        request_id=request_id, timeout=timeout, cancel_event=cancel_event
                    )
                    if not response.get("ok"):
                        raise RuntimeError(
                            f"gsv_tts stream synthesize failed: {response.get('error', 'unknown error')}"
                        )
                    chunk = response.get("audio_bytes")
                    if chunk:
                        yield chunk
                    if response.get("is_final"):
                        return
        finally:
            self._end_request()

    def _submit_request(self, message):
        self.request_queue.put(message)
        mark_tts("submitted")

    @contextmanager
    def _stream_lock(self, cancel_event: threading.Event | None):
        while not self._synthesize_lock.acquire(timeout=0.1):
            if cancel_event is not None and cancel_event.is_set():
                raise TTSStreamCancelled()
            if self._stopping:
                raise RuntimeError("gsv_tts worker is stopping")
        try:
            if cancel_event is not None and cancel_event.is_set():
                raise TTSStreamCancelled()
            mark_tts("lock_acquired")
            yield
        finally:
            self._synthesize_lock.release()

    def _wait_for_worker_ready(self, timeout: float) -> bool:
        if not self.ready_event:
            return False

        deadline = time.monotonic() + timeout
        while not self.ready_event.wait(timeout=min(0.2, timeout)):
            timeout = deadline - time.monotonic()
            if timeout <= 0 or not self.server_process or not self.server_process.is_alive():
                return False

        if self.response_queue:
            try:
                while True:
                    msg = self.response_queue.get_nowait()
                    if msg.get("request_id") == "__boot__" and not msg.get("ok"):
                        self.logger.error(msg.get("traceback", msg.get("error", "boot failed")))
                        return False
            except Empty:
                pass

        return (
            self.server_process is not None
            and self.server_process.is_alive()
            and not self._stopping
            and not self.stop_event.is_set()
        )

    def _wait_for_response(
        self, request_id: str, timeout: int, cancel_event: threading.Event | None = None
    ) -> Dict[str, Any]:
        start_time = time.time()
        while (time.time() - start_time) < timeout:
            if cancel_event is not None and cancel_event.is_set():
                raise TTSStreamCancelled()
            if self._stopping or (self.stop_event is not None and self.stop_event.is_set()):
                raise RuntimeError("gsv_tts worker is stopping")
            if self.server_process and not self.server_process.is_alive():
                raise RuntimeError("gsv_tts worker exited unexpectedly")

            if not self.response_queue:
                raise RuntimeError("gsv_tts response queue is unavailable")

            if self.server_process and not self.server_process.is_alive():
                raise RuntimeError("gsv_tts worker exited unexpectedly")

            try:
                remaining = max(0.1, timeout - (time.time() - start_time))
                message = self.response_queue.get(timeout=min(1.0, remaining))
            except Empty:
                continue

            if message.get("request_id") == request_id:
                if "tts_phase" in message:
                    record_tts_worker_event(message["tts_phase"], message["monotonic_ns"])
                return message

            self.logger.warning(f"Discarding unexpected response id: {message.get('request_id')}")

        raise TimeoutError(f"Timed out waiting for gsv_tts response ({request_id})")
