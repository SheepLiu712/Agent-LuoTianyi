import json
import os
import threading
from typing import Any, Dict, Generator

from src.agent.skills.expression.speaking.errors import TTSStreamCancelled
from src.agent.skills.expression.speaking.tts_server import TTSServer
from src.utils.asyncio_helpers import run_sync_owned
from src.utils.logger import get_logger


class ReferenceAudio:
    def __init__(self, audio_path: str, lyrics: str) -> None:
        self.audio_path = audio_path
        self.lyrics = lyrics

    def __repr__(self):
        return f"ReferenceAudio(audio_path={self.audio_path}, lyrics={self.lyrics})"

    def __str__(self):
        return self.__repr__()


class TTSModule:
    """
    Client module for interacting with the running GPT-SoVITS server.
    Handles reference audio management and speech synthesis requests.
    """

    def __init__(self, tts_config: Dict[str, Any], tts_server: TTSServer) -> None:
        self.logger = get_logger("TTSModule")
        self.config = tts_config
        self.quiet_logs = tts_config.get("suppress_worker_output", True)
        self.tts_server = tts_server

        self.character_name = tts_config.get("character_name", "LuoTianyi")
        self.language = tts_config.get("language", "zh")

        self.tone_reference_audio_projection: Dict[str, str] = self._prepare_tone_reference_audio_projection(
            tts_config.get("interface_config_path", "res/tts/luotianyi/tts_interface_config.json")
        )
        self.reference_audio: Dict[str, ReferenceAudio] = self._prepare_reference_audio(
            tts_config.get("reference_audio_dir", ""), tts_config.get("reference_audio_lyrics", "")
        )
        self._info("TTSModule initialized with gsv_tts worker backend")

    def _debug(self, message: str) -> None:
        if not self.quiet_logs:
            self.logger.debug(message)

    def _info(self, message: str) -> None:
        if not self.quiet_logs:
            self.logger.info(message)

    def _prepare_reference_audio(
        self, reference_audio_dir: str, reference_audio_lyrics: str
    ) -> Dict[str, ReferenceAudio]:
        if not os.path.exists(reference_audio_lyrics):
            self.logger.warning(f"Reference audio lyrics file not found: {reference_audio_lyrics}")
            return {}

        try:
            with open(reference_audio_lyrics, "r", encoding="utf-8") as f:
                reference_audio_lyrics_data: Dict[str, str] = json.load(f)
        except Exception as e:
            self.logger.error(f"Failed to load reference lyrics: {e}")
            return {}

        reference_audio = {}
        if os.path.exists(reference_audio_dir):
            for reference_audio_file in os.listdir(reference_audio_dir):
                if reference_audio_file.lower().endswith((".wav", ".mp3")):
                    audio_path = os.path.join(reference_audio_dir, reference_audio_file)
                    reference_audio_file_name = reference_audio_file.rsplit(".", 1)[0]
                    # Use absolute path for the server to access local files if server is local
                    abs_audio_path = os.path.abspath(audio_path)
                    reference_audio[reference_audio_file_name] = ReferenceAudio(
                        audio_path=abs_audio_path, lyrics=reference_audio_lyrics_data.get(reference_audio_file_name, "")
                    )
        self._info(f"Loaded {len(reference_audio)} reference audio files.")
        return reference_audio

    def _prepare_tone_reference_audio_projection(self, config_path: str) -> Dict[str, str]:
        if not os.path.exists(config_path):
            self.logger.warning(f"Tone reference audio config file not found: {config_path}")
            return {}
        try:
            with open(config_path, "r", encoding="utf-8") as f:
                config_data = json.load(f)
            return config_data.get("tone_ref_audio_projection", {})
        except Exception as e:
            self.logger.error(f"Failed to load tone reference audio projection: {e}")
            return {}

    def get_available_tones(self) -> list[str]:
        """获取可用的语气列表"""
        return list(self.tone_reference_audio_projection.keys())

    async def synthesize_speech_with_tone(self, text: str, tone: str) -> bytes:
        """
        根据指定语气合成语音, 异步调用，返回音频数据 bytes

        Args:
            text: 要合成的文本
            tone: 语气 key

        Returns:
            bytes: WAV 格式音频数据
        """
        ref_audio_name = self.tone_reference_audio_projection.get(tone)
        if not ref_audio_name:
            self.logger.warning(f"Tone '{tone}' not found, falling back to default or first available.")
            if self.tone_reference_audio_projection:
                ref_audio_name = next(iter(self.tone_reference_audio_projection.values()))
            else:
                raise ValueError("No reference audio available.")

        return await self.synthesize_speech(text, ref_audio_name)

    async def synthesize_speech(self, text: str, ref_audio_key: str) -> bytes:
        """
        合成语音的核心方法 (异步)

        Args:
            text: 要合成的文本
            ref_audio_key: 参考音频的键名 (文件名不含后缀)

        Returns:
            bytes: WAV 格式音频数据
        """
        ref_audio_obj = self.reference_audio.get(ref_audio_key)
        if ref_audio_obj is None:
            raise ValueError(f"Reference audio '{ref_audio_key}' not found.")

        payload = {
            "text": text,
            "text_lang": self.language,
            "ref_audio_path": ref_audio_obj.audio_path,
            "prompt_lang": self.language,
            "prompt_text": ref_audio_obj.lyrics,
        }

        self._debug(f"Sending TTS request for text: {text[:20]}...")

        try:
            # Keep the event loop responsive while retaining shutdown ownership.
            audio_bytes = await run_sync_owned(
                self.tts_server.synthesize,
                payload["text"],
                payload["ref_audio_path"],
                payload["ref_audio_path"],
                payload["prompt_text"],
            )
            self._debug(f"TTS synthesis successful for text: {text[:20]}...")
            return audio_bytes
        except Exception as e:
            self.logger.error(f"TTS Request failed: {e}")
            raise

    def stream_synthesize_speech_with_tone(
        self, text: str, tone: str, *, cancel_event: threading.Event | None = None
    ) -> Generator[bytes, None, None]:
        """
        根据指定语气流式合成语音，返回可直接拼接写入文件的 bytes 片段生成器；cancel_event 仅取消本次请求。
        """
        ref_audio_name = self.tone_reference_audio_projection.get(tone)
        if not ref_audio_name:
            self.logger.warning(f"Tone '{tone}' not found, falling back to default or first available.")
            if self.tone_reference_audio_projection:
                ref_audio_name = next(iter(self.tone_reference_audio_projection.values()))
            else:
                raise ValueError("No reference audio available.")

        return self.stream_synthesize_speech(text, ref_audio_name, cancel_event=cancel_event)

    def stream_synthesize_call_pcm_with_tone(
        self, text: str, tone: str, *, cancel_event: threading.Event | None = None
    ) -> Generator[bytes, None, None]:
        """使用 worker 的完整 clip 边界生成 24 kHz PCM16 单声道。"""
        ref_audio_name = self.tone_reference_audio_projection.get(tone)
        if not ref_audio_name:
            if not self.tone_reference_audio_projection:
                raise ValueError("No reference audio available.")
            ref_audio_name = next(iter(self.tone_reference_audio_projection.values()))
        ref_audio_obj = self.reference_audio.get(ref_audio_name)
        if ref_audio_obj is None:
            raise ValueError(f"Reference audio '{ref_audio_name}' not found.")
        yield from self.tts_server.stream_synthesize_call_pcm(
            text=text,
            spk_audio_path=ref_audio_obj.audio_path,
            prompt_audio_path=ref_audio_obj.audio_path,
            prompt_audio_text=ref_audio_obj.lyrics,
            cancel_event=cancel_event,
        )

    def stream_synthesize_speech(
        self, text: str, ref_audio_key: str, *, cancel_event: threading.Event | None = None
    ) -> Generator[bytes, None, None]:
        """
        流式合成语音的核心方法，返回 bytes 片段生成器。
        """
        ref_audio_obj = self.reference_audio.get(ref_audio_key)
        if ref_audio_obj is None:
            raise ValueError(f"Reference audio '{ref_audio_key}' not found.")

        self._debug(f"Sending streaming TTS request for text: {text[:20]}...")

        try:
            for chunk in self.tts_server.stream_synthesize(
                text=text,
                spk_audio_path=ref_audio_obj.audio_path,
                prompt_audio_path=ref_audio_obj.audio_path,
                prompt_audio_text=ref_audio_obj.lyrics,
                cancel_event=cancel_event,
            ):
                if chunk:
                    yield chunk
            self._debug(f"Streaming TTS synthesis successful for text: {text[:20]}...")
        except TTSStreamCancelled:
            raise
        except Exception as e:
            self.logger.error(f"Streaming TTS Request failed: {e}")
            raise

    def encode_audio_to_base64(self, audio_bytes: bytes) -> str:
        """
        将音频 bytes 编码为 base64 字符串
        """
        if not audio_bytes:
            return ""
        import base64

        return base64.b64encode(audio_bytes).decode("utf-8")

    def shutdown(self) -> None:
        """Stop the dedicated TTS worker owned by this module."""
        self.tts_server.stop()


def init_tts_module(tts_config: Dict[str, Any], *, defer_ready: bool = False) -> TTSModule:
    server_config_path = tts_config.get("server_config_path", "res/tts/luotianyi/tts_infer.yaml")
    tts_server = TTSServer(
        config_path=server_config_path,
        suppress_worker_output=tts_config.get("suppress_worker_output", True),
        trim_startup_memory=tts_config.get("trim_startup_memory", True),
    )
    try:
        if defer_ready:
            tts_server.launch()
        else:
            tts_server.start()
        return TTSModule(tts_config=tts_config, tts_server=tts_server)
    except BaseException:
        try:
            tts_server.stop()
        except Exception as error:
            get_logger(__name__).error(f"TTS module initialization rollback failed: {error}")
        raise
