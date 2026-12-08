"""清理尚未接纳到 Memory 的歌曲简介。"""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from src.infrastructure.persistence.song_knowledge import Song, get_song_session


def clean_text(text: str) -> str:
    return "".join(text.split())


def clean_database_introductions():
    with get_song_session() as session, session.begin():
        session.connection().exec_driver_sql("BEGIN IMMEDIATE")
        songs = session.query(Song).all()
        changes = [(song, clean_text(song.introduction)) for song in songs]
        changes = [(song, cleaned) for song, cleaned in changes if cleaned != song.introduction]
        for song, cleaned in changes:
            if song.index_state is not None or song.input_hash is not None:
                raise RuntimeError(f"歌曲 {song.uuid} 已由 Memory 接纳，必须通过离线修订并重建索引")
            song.introduction = cleaned
    print(f"已清理 {len(changes)} 首歌曲简介。")


if __name__ == "__main__":
    clean_database_introductions()
