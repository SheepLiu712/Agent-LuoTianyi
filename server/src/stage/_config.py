"""仅校验 Stage 和管理器各自使用的配置。"""

import math
from dataclasses import dataclass


@dataclass(frozen=True)
class _StageConfig:
    response_wait: float = 1.0
    typing_wait: float = 10.0
    image_selection_wait: float = 60.0
    voice_recording_wait: float = 40.0
    voice_commit_wait: float = 15.0
    first_login_wait: float = 1.0
    playback_ack_timeout: float = 180.0
    proactive_idle_seconds: float = 30.0
    proactive_half_life_seconds: float = 60.0
    proactive_threshold: float = 0.5
    max_stimuli: int = 256
    max_plans: int = 64
    termination_timeout: float = 90.0

    @classmethod
    def from_dict(cls, config: dict) -> "_StageConfig":
        if not isinstance(config, dict):
            raise TypeError("stage config must be a dictionary")
        values = {
            key: config.get(key, default)
            for key, default in (
                ("max_stimuli", 256),
                ("max_plans", 64),
                ("termination_timeout", 90.0),
                ("response_wait", 1.0),
                ("typing_wait", 10.0),
                ("image_selection_wait", 60.0),
                ("voice_recording_wait", 40.0),
                ("voice_commit_wait", 15.0),
                ("first_login_wait", 1.0),
                ("playback_ack_timeout", 180.0),
                ("proactive_idle_seconds", 30.0),
                ("proactive_half_life_seconds", 60.0),
                ("proactive_threshold", 0.5),
            )
        }
        for key in ("max_stimuli", "max_plans"):
            if type(values[key]) is not int or values[key] <= 0:
                raise ValueError(f"{key} must be a positive integer")
        for key in (
            "termination_timeout",
            "response_wait",
            "typing_wait",
            "image_selection_wait",
            "voice_recording_wait",
            "voice_commit_wait",
            "first_login_wait",
            "playback_ack_timeout",
            "proactive_idle_seconds",
            "proactive_half_life_seconds",
        ):
            value = values[key]
            if type(value) not in (int, float) or not math.isfinite(value) or value <= 0:
                raise ValueError(f"{key} must be positive and finite")
        threshold = values["proactive_threshold"]
        if type(threshold) not in (int, float) or not math.isfinite(threshold) or threshold < 0:
            raise ValueError("proactive_threshold must be nonnegative and finite")
        return cls(**values)
