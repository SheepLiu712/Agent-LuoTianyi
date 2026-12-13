"""普通文本检索的可见性投影。与关键词写入共用固定连接和入口锁。"""

from dataclasses import dataclass, field
from itertools import product

from sqlalchemy import select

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


@dataclass
class _Group:
    hits: dict[str, str] = field(default_factory=dict)
    pending: set[str] = field(default_factory=set)
    incomplete: set[str] = field(default_factory=set)


class VisibilityIndex:
    """按对象权限、内容权限和种类分组。缺片和未就绪只阻断有权检索该组的请求。"""

    def __init__(self):
        self._groups = {}
        self._version = None
        self.dirty_contents: set[str] = set()
        self.dirty_users: set[str] = set()

    def sync(self, db, version):
        if self._version == version and not self.dirty_contents and not self.dirty_users:
            return
        rebuild = self._version != version
        self._version = None
        if rebuild:
            self._groups.clear()
            self._load(db)
        else:
            for user in self.dirty_users:
                for key in list(self._groups):
                    if key[1][2] == user:
                        del self._groups[key]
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
            )
            .select_from(objects.join(contents, c.object_id == o.id).outerjoin(chunks, f.content_id == c.id))
            .where(o.kind.not_in(SPECIAL_KINDS))
        )
        if condition is not None:
            statement = statement.where(condition)
        for kind, om, oc, ou, cm, cc, cu, node, state, key, fragment_state in db.execute(statement):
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
                group.hits[key] = node

    def hits(self, scope: SearchScope) -> dict[str, str]:
        result = {}
        for key in _grants(scope):
            for kind, group in self._groups.get(key, {}).items():
                if scope.kinds and kind not in scope.kinds:
                    continue
                if group.pending:
                    raise IndexConfigurationConflict("content index pending; retry or explicitly rebuild")
                if group.incomplete:
                    raise IndexConfigurationConflict("content projection missing or pending")
                result.update(group.hits)
        return result
