"""Singing skill integration tests."""

import os
import sys
from pathlib import Path

import pytest

server_root = str(Path(__file__).resolve().parents[3])
if server_root not in sys.path:
    sys.path.insert(0, server_root)

from src.agent.skills.expression.singing import SingingBackend
from src.utils.helpers import load_config


@pytest.fixture(scope="module", autouse=True)
def server_cwd():
    old_cwd = os.getcwd()
    os.chdir(server_root)
    try:
        yield
    finally:
        os.chdir(old_cwd)


CHARACTER_ID = "luotianyi"
KNOWN_SONG = "66CCFF"
UNKNOWN_SONG = "这首不存在的测试歌"


@pytest.fixture(scope="module")
def capability_config():
    return load_config("config/config.json")["agent_runtime"]["skills"]


@pytest.fixture(scope="module")
def singing_capability(capability_config):
    return SingingBackend(capability_config["singing"])


def test_singing_config_is_valid(capability_config):
    sing_cfg = capability_config.get("singing", {})
    assert "characters" in sing_cfg
    assert CHARACTER_ID in sing_cfg["characters"]

    character_cfg = sing_cfg["characters"][CHARACTER_ID]
    resource_path = character_cfg.get("resource_path")
    assert resource_path
    assert Path(resource_path).exists()
    assert (Path(resource_path) / "songs").exists()
    assert (Path(resource_path) / "metadata.json").exists()


@pytest.mark.asyncio
async def test_real_song_catalog_preserves_exact_resources(singing_capability):
    from support.skill_support import invocation

    from src.agent.skills.expression.singing import SingingSkill

    skill = SingingSkill({}, backend=singing_capability)
    call = invocation(character_id=CHARACTER_ID)
    catalog = {item.song_id: item for item in skill.candidates(call)}

    assert {"Hello & Bye , Days", "HelloByeDays", KNOWN_SONG} <= catalog.keys()
    assert UNKNOWN_SONG not in catalog
    for song_id in ("Hello & Bye , Days", "HelloByeDays", KNOWN_SONG):
        candidate = catalog[song_id]
        segment_id = candidate.segment_ids[0]
        segment = await skill.verify_segment(call, song_id=song_id, segment_id=segment_id)
        assert (segment.song_id, segment.segment_id) == (song_id, segment_id)
        assert (await skill.render(call, song_id=song_id, segment_id=segment_id)).startswith(b"RIFF")
