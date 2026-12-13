"""Memory 与统一存储之间的写入数据契约，不暴露数据库连接或模型客户端。"""

from dataclasses import dataclass
from typing import Literal, NamedTuple, TypedDict

from typing_extensions import NotRequired


class ObjectRow(TypedDict):
    """对象表完整记录；时间为 UTC ISO 8601 字符串，未知发生时间为空。"""

    id: str
    kind: str
    source_namespace: str
    source_record_id: str
    owner_character_id: str
    subject_user_id: str | None
    visibility: str
    occurred_at: str | None
    created_at: str


class AcceptanceRow(TypedDict):
    """一次业务输入的接纳记录；input_hash 是规范化输入的摘要。"""

    id: str
    owner_character_id: str
    source_namespace: str
    source_record_id: str
    input_kind: str
    object_id: str
    input_hash: str
    created_at: str


class MaterialMapItem(TypedDict):
    """原始材料在内容正文中的映射；start/end 为左闭右开的字符位置。"""

    source_namespace: str
    source_record_id: str
    position: int
    speaker: Literal["user", "character"] | None
    speaker_id: str | None
    occurred_at: str | None
    start: int
    end: int
    report_id: NotRequired[str]


class ContentRow(TypedDict):
    """内容表完整记录；权限、材料映射和索引状态均保留在 SQL 中。"""

    id: str
    object_id: str
    acceptance_id: str
    content_kind: str
    position: int
    owner_character_id: str
    subject_user_id: str | None
    visibility: str
    content: str
    material_map: list[MaterialMapItem]
    reply_to_content_id: str | None
    occurred_at: str | None
    created_at: str
    index_state: Literal["pending", "ready"]
    index_config_hash: str | None


class ChunkRow(TypedDict):
    """片段表完整记录；id 对应 Chroma 记录标识，不含向量数组。"""

    id: str
    content_id: str
    position: int
    start_offset: int
    end_offset: int
    chunk_text: str
    term_counts: dict[str, int]
    token_count: int
    index_config_hash: str
    index_state: Literal["pending", "ready"]


class ReadyChunk(NamedTuple):
    """就绪片段的同步投影，保留词频 JSON 原始字节，仅变更时解码。"""

    id: str
    content_id: str
    chunk_text: str
    raw_terms: bytes
    token_count: int


class LexicalProjection(TypedDict):
    """单个片段的关键词投影；由存储层分词后提交至 SQL。"""

    id: str
    term_counts: dict[str, int]
    token_count: int


class FragmentInput(TypedDict):
    """Memory 确定的切片；向量标识及索引配置由存储层生成。"""

    content_id: str
    position: int
    start_offset: int
    end_offset: int
    chunk_text: str


class SongRecord(TypedDict):
    uuid: str
    name: str
    aliases: tuple[str, ...]
    introduction: str
    lyrics: str | None
    uploader: str | None
    singers: tuple[str, ...]
    lyric_keywords: tuple[str, ...]


@dataclass(frozen=True)
class AcceptedSong:
    record: SongRecord
    owner: str
    occurred_at: str | None
    input_hash: str
    object_id: str


@dataclass(frozen=True)
class MemoryWriteBatch:
    """同一次接纳的完整正本与切片；上游已校验业务结构和权限。"""

    obj: ObjectRow | None  # 评论只携带已接纳的根帖引用。
    acceptance: AcceptanceRow
    nodes: list[ContentRow]
    fragments: list[FragmentInput]
    dynamic_reply: tuple[str, str, str] | None = None


@dataclass(frozen=True)
class StoredWriteResult:
    """存储成功结果；仅在全部必要索引完成或核对通过后返回。"""

    object_id: str
    content_ids: tuple[str, ...]
    created: bool


@dataclass(frozen=True)
class SearchScope:
    """检索初筛参数。动态权限和用户时区日期仍由业务层判断。"""

    character_id: str
    user_id: str | None
    scopes: tuple[str, ...]
    kinds: tuple[str, ...]
    object_id: str | None
    song_id: str | None
    event_id: str | None
    ranked_without_date: bool


@dataclass(frozen=True)
class SearchSnapshot:
    """初筛专用，只包含权限、定位、就绪检查和曲目匹配所需字段。"""

    objects: list[dict]
    contents: list[dict]
    chunks: list[dict]
    static_hits: dict[str, str]


@dataclass(frozen=True)
class MemorySnapshot:
    """同一 SQL 读取事务取得的正本与投影；仅供 Memory 内部筛选。"""

    objects: list[ObjectRow]
    contents: list[ContentRow]
    chunks: list[ChunkRow]


@dataclass(frozen=True)
class VectorHit:
    chunk_id: str
    distance: float


@dataclass(frozen=True)
class KeywordHit:
    chunk_id: str
    score: float
