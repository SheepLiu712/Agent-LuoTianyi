"""既有处理器测试的能力替身；不替代正式装配测试。"""

from types import SimpleNamespace


def stub_retrieval(memories):
    async def search(invocation, *, query):
        return await memories[invocation.character_id].search_memory_context_for_topic(
            invocation.require_user_id(), list(query.clues)
        )

    return SimpleNamespace(search=search)


def song_material(manager):
    def song_information(invocation, *, song_id, segment_id=None):
        canonical, segments = manager.can_i_sing_song(song_id)
        return canonical, tuple(segments), manager.get_full_lyrics(song_id)

    return SimpleNamespace(song_information=song_information)
