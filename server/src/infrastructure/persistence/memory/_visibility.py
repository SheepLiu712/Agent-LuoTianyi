"""普通文本检索的可见性投影。与关键词写入共用固定连接和入口锁。"""

from dataclasses import dataclass, field
from itertools import product

import numpy as np
from sqlalchemy import literal_column, select

from .errors import IndexConfigurationConflict
from .records import SearchScope
from .schema import chunks, contents, objects

SPECIAL_KINDS = ("song", "dynamic_thread")


def _rule(mode, owner, user):
    if mode == "public":
        return (mode, None, None)
    if mode == "character_private":
        return (mode, owner, None)
    if mode == "user_private":
        return (mode, None, user)
    if mode == "user_character_private":
        return (mode, owner, user)
    raise ValueError("unknown stored visibility")


def _grants(scope: SearchScope):
    rules = []
    if "public" in scope.scopes:
        rules.append(_rule("public", None, None))
    if "character" in scope.scopes:
        rules.append(_rule("character_private", scope.character_id, None))
    if "user" in scope.scopes and scope.user_id is not None:
        rules.extend(
            _rule(mode, scope.character_id, scope.user_id) for mode in ("user_private", "user_character_private")
        )
    return product(rules, repeat=2)


# rowid 只在当前 SQLite 快照内定位。按非空块保存位图，避免为每个用户分配全库空间。
BLOCK = 4096
CHUNK_NUMBER = literal_column("memory_chunks.rowid")


def _mask(bits):
    packed = np.frombuffer(bits.to_bytes(BLOCK // 8, "little"), dtype=np.uint8)
    return np.unpackbits(packed, bitorder="little").view(np.bool_)


def _selected(values, bits):
    # 稀疏块跳过连续的零位，稠密块交给 NumPy 批量取值。
    if bits.bit_count() <= 16:
        selected = []
        while bits:
            bit = bits.bit_length() - 1
            selected.append(values[bit])
            bits ^= 1 << bit
        return selected
    return values[_mask(bits)].tolist()


@dataclass
class _Group:
    blocks: dict[int, int] = field(default_factory=dict)
    pending: set[str] = field(default_factory=set)
    incomplete: set[str] = field(default_factory=set)


class VisibilityIndex:
    """按对象权限、内容权限和种类分组。缺片和未就绪只阻断有权检索该组的请求。"""

    def __init__(self):
        self._groups = {}
        self._keys = {}
        self._version = None
        self.dirty_contents: set[str] = set()
        self.dirty_users: set[str] = set()

    def canonical_id(self, number, key):
        """全量装载时让倒排表和可见性索引复用同一片段标识字符串。"""
        block, bit = divmod(number, BLOCK)
        values = self._keys.get(block)
        if values is not None and values[bit] == key:
            return values[bit]
        return key

    def _discard_user(self, user):
        for key in list(self._groups):
            if key[1][2] != user:
                continue
            for group in self._groups.pop(key).values():
                for block, bits in group.blocks.items():
                    values = self._keys[block]
                    values[_mask(bits)] = None
                    if not any(values):
                        del self._keys[block]

    def sync(self, db, version):
        if self._version == version and not self.dirty_contents and not self.dirty_users:
            return
        rebuild = self._version != version
        self._version = None
        if rebuild:
            self._groups.clear()
            self._keys.clear()
            self._load(db)
        else:
            for user in self.dirty_users:
                self._discard_user(user)
            for user in self.dirty_users:
                self._load(db, contents.c.subject_user_id == user)
            ids = list(self.dirty_contents)
            for start in range(0, len(ids), 500):
                self._load(db, contents.c.id.in_(ids[start : start + 500]))
        self.dirty_users.clear()
        self.dirty_contents.clear()
        self._version = version

    def _load(self, db, condition=None):
        o, c, f = objects.c, contents.c, chunks.c
        statement = (
            select(
                o.kind,
                o.visibility,
                o.owner_character_id,
                o.subject_user_id,
                c.visibility,
                c.owner_character_id,
                c.subject_user_id,
                c.id,
                c.index_state,
                f.id,
                f.index_state,
                CHUNK_NUMBER,
            )
            .select_from(objects.join(contents, c.object_id == o.id).outerjoin(chunks, f.content_id == c.id))
            .where(o.kind.not_in(SPECIAL_KINDS))
        )
        if condition is not None:
            statement = statement.where(condition)
        for kind, om, oc, ou, cm, cc, cu, node, state, key, fragment_state, number in db.execute(statement):
            permissions = (_rule(om, oc, ou), _rule(cm, cc, cu))
            kinds = self._groups.setdefault(permissions, {})
            if kind not in kinds:
                kinds[kind] = _Group()
            group = kinds[kind]
            if state != "ready":
                group.pending.add(node)
            elif fragment_state != "ready":
                group.incomplete.add(node)
            else:
                group.pending.discard(node)
                block, bit = divmod(number, BLOCK)
                if block not in self._keys:
                    self._keys[block] = np.empty(BLOCK, dtype=object)
                self._keys[block][bit] = key
                group.blocks[block] = group.blocks.get(block, 0) | (1 << bit)

    def hits(self, scope: SearchScope) -> set[str]:
        union = {}
        for key in _grants(scope):
            for kind, group in self._groups.get(key, {}).items():
                if scope.kinds and kind not in scope.kinds:
                    continue
                if group.pending:
                    raise IndexConfigurationConflict("content index pending; retry or explicitly rebuild")
                if group.incomplete:
                    raise IndexConfigurationConflict("content projection missing or pending")
                for block, bits in group.blocks.items():
                    union[block] = union.get(block, 0) | bits
        result = set()
        for block, bits in union.items():
            result.update(_selected(self._keys[block], bits))
        return result
