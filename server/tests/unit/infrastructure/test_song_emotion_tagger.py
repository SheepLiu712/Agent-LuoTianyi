import sys
from pathlib import Path

server_root = str(Path(__file__).resolve().parents[3])
if server_root not in sys.path:
    sys.path.insert(0, server_root)

import pytest

from src.agent.skills.expression.singing import SongEmotionTagger


class FakeEmotionLLM:
    def __init__(self, response):
        self.response = response
        self.calls = []

    async def generate_response(self, **kwargs):
        self.calls.append(kwargs)
        return self.response


def test_song_emotion_tags_are_normalized_and_restricted():
    tags = SongEmotionTagger.parse_tags('{"emotion_tags":["温柔", "温柔", "无关标签", "帅气", "伤感", "愤怒"]}')

    assert tags == ["温柔", "帅气", "伤感", "愤怒"]


@pytest.mark.asyncio
async def test_song_emotion_tagger_labels_the_learned_song():
    llm = FakeEmotionLLM('{"emotion_tags":["积极"]}')
    tagger = SongEmotionTagger()
    tagger.llm = llm

    assert await tagger.tag_song("测试歌", "歌词") == ["积极"]
    assert llm.calls[0]["mode"] == "tag_song"
