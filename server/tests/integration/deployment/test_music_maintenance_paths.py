import json
import sqlite3
import subprocess
import sys
from pathlib import Path

import pytest

from src.agent.skills.cognitive.song_entity_linker import SongEntityLinker

SCRIPTS = Path(__file__).resolve().parents[3] / "scripts"


def test_song_import_and_keyword_tools_update_the_selected_instance(tmp_path, monkeypatch):
    data_dir = tmp_path / "instance"
    monkeypatch.setenv("AGENTLUO_DATA_DIR", str(data_dir))
    knowledge = data_dir / "knowledge"
    corpus = knowledge / "歌曲合集"
    corpus.mkdir(parents=True)
    song, lyric = "测试歌曲", "这是一句用于识别歌曲的歌词"
    (corpus / f"{song}.json").write_text(
        json.dumps({"name": song, "lyrics": lyric, "summary": "测试简介"}), encoding="utf-8"
    )

    for script in (
        "add_song.py",
        "music/build_song_keywords.py",
        "music/clean_short_lyric_keywords.py",
        "rewrite_lyric_keyword_values.py",
    ):
        subprocess.run([sys.executable, str(SCRIPTS / script)], cwd=tmp_path, check=True)

    with sqlite3.connect((knowledge / "knowledge_db.db").as_uri() + "?mode=ro", uri=True) as conn:
        assert conn.execute("SELECT name FROM songs").fetchall() == [(song,)]
    linker = SongEntityLinker({})
    assert linker.extract_and_verify(lyric) == [f"{lyric}是《{song}》的歌词"]


@pytest.mark.parametrize("index_state,input_hash", [("pending", None), ("ready", "accepted"), (None, "accepted")])
def test_clean_intro_refuses_to_modify_accepted_song(tmp_path, monkeypatch, index_state, input_hash):
    from src.infrastructure.persistence.song_knowledge import open_song_database

    monkeypatch.setenv("AGENTLUO_DATA_DIR", str(tmp_path))
    directory = tmp_path / "knowledge"
    open_song_database({"db_folder": str(directory), "db_file": "knowledge_db.db"}).dispose()
    with sqlite3.connect(directory / "knowledge_db.db") as conn:
        conn.executemany(
            "INSERT INTO songs(uuid, name, safe_name, introduction, lyrics, index_state, input_hash) "
            "VALUES (?, ?, ?, ?, '', ?, ?)",
            [
                ("legacy", "旧歌", "旧歌", "旧 歌", None, None),
                ("accepted", "新歌", "新歌", "歌曲 介绍", index_state, input_hash),
            ],
        )
    script = [sys.executable, "-X", "utf8", str(SCRIPTS / "clean_intro.py")]
    result = subprocess.run(script, cwd=tmp_path, capture_output=True, encoding="utf-8")
    assert result.returncode != 0
    assert "离线修订并重建索引" in result.stderr
    with sqlite3.connect(directory / "knowledge_db.db") as conn:
        assert conn.execute("SELECT introduction FROM songs ORDER BY uuid").fetchall() == [("歌曲 介绍",), ("旧 歌",)]
        conn.execute("UPDATE songs SET introduction='歌曲介绍' WHERE uuid='accepted'")
    subprocess.run(script, cwd=tmp_path, check=True)
    with sqlite3.connect(directory / "knowledge_db.db") as conn:
        assert conn.execute(
            "SELECT introduction, index_state, input_hash FROM songs WHERE uuid='accepted'"
        ).fetchone() == ("歌曲介绍", index_state, input_hash)
        assert conn.execute("SELECT introduction FROM songs WHERE uuid='legacy'").fetchone() == ("旧歌",)


def test_add_song_keeps_accepted_record_when_json_is_renamed(tmp_path, monkeypatch):
    from src.infrastructure.persistence.song_knowledge import open_song_database

    monkeypatch.setenv("AGENTLUO_DATA_DIR", str(tmp_path))
    directory = tmp_path / "knowledge"
    open_song_database({"db_folder": str(directory), "db_file": "knowledge_db.db"}).dispose()
    with sqlite3.connect(directory / "knowledge_db.db") as conn:
        conn.execute(
            "INSERT INTO songs(uuid, name, safe_name, introduction, lyrics, index_state, input_hash) "
            "VALUES ('owned', '纸飞机', '原名', '原简介', '原歌词', 'ready', '已接纳')"
        )
    corpus = directory / "歌曲合集"
    corpus.mkdir()
    (corpus / "新文件名.json").write_text(
        json.dumps({"name": "纸飞机", "summary": "改写的简介", "lyrics": "改写的歌词"}), encoding="utf-8"
    )
    subprocess.run([sys.executable, "-X", "utf8", str(SCRIPTS / "add_song.py")], cwd=tmp_path, check=True)
    with sqlite3.connect(directory / "knowledge_db.db") as conn:
        assert conn.execute("SELECT uuid, introduction, lyrics, index_state, input_hash FROM songs").fetchall() == [
            ("owned", "原简介", "原歌词", "ready", "已接纳")
        ]
