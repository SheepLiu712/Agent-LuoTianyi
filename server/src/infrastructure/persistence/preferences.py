"""短事务内串行核对版本与操作回执。模型等待期间不持有数据库连接。"""

import json
import time
from dataclasses import asdict

from sqlalchemy import text

from src.domain.preferences import CHARACTER, Preferences, candidates

from .database.sql_database import ConversationContext, InteractionPreference, PreferenceReceipt, User


def load(db, uid):
    row = db.get(InteractionPreference, (uid, CHARACTER))
    return Preferences(**json.loads(row.state_json)) if row else Preferences()


def save(db, uid, state):
    db.merge(
        InteractionPreference(
            user_id=uid,
            character_id=CHARACTER,
            revision=state.revision,
            has_pending=int(bool(state.pending)),
            state_json=json.dumps(asdict(state), ensure_ascii=False),
        )
    )


def reset(db, uid):
    db.query(PreferenceReceipt).filter_by(user_id=uid).delete()
    db.query(InteractionPreference).filter_by(user_id=uid).delete()
    state = Preferences()
    state.advance()
    save(db, uid, state)


def decode(raw):
    for _ in range(8):
        if isinstance(raw, dict):
            return raw
        if not isinstance(raw, str):
            break
        try:
            raw = json.loads(raw)
        except ValueError:
            break
    return None


class PreferenceStore:
    def __init__(self, sessions):
        self.sessions = sessions

    def read(self, uid):
        with self.sessions() as db:
            return load(db, uid)

    def summary(self, uid):
        with self.sessions() as db:
            summary = (
                db.query(ConversationContext.context_summary).filter_by(user_id=uid, character_id=CHARACTER).scalar()
            )
            return (summary or "")[-1200:]

    def result(self, uid, rid):
        with self.sessions() as db:
            receipt = db.get(PreferenceReceipt, (uid, CHARACTER, rid))
            if receipt and receipt.expires > time.time():
                return json.loads(receipt.result_json)
            return None

    def reserve(self, uid, rid, fingerprint, initial):
        with self.sessions() as db:
            db.execute(text("BEGIN IMMEDIATE"))
            db.query(PreferenceReceipt).filter(PreferenceReceipt.expires <= time.time()).delete()
            receipt = db.get(PreferenceReceipt, (uid, CHARACTER, rid))
            if receipt:
                return None, json.loads(receipt.result_json) if receipt.fingerprint == fingerprint else None
            state = load(db, uid)
            db.add(
                PreferenceReceipt(
                    user_id=uid,
                    character_id=CHARACTER,
                    request_id=rid,
                    fingerprint=fingerprint,
                    expires=int(time.time()) + 600,
                    result_json=json.dumps(initial),
                )
            )
            db.commit()
            return state, None

    def finish(self, uid, rid, base, state, result, conflict):
        with self.sessions() as db:
            db.execute(text("BEGIN IMMEDIATE"))
            receipt = db.get(PreferenceReceipt, (uid, CHARACTER, rid))
            if not receipt or json.loads(receipt.result_json)["trace_id"] != result["trace_id"]:
                return conflict
            if load(db, uid).revision != base:
                result = conflict
            elif state:
                save(db, uid, state)
            receipt.result_json = json.dumps(result, ensure_ascii=False)
            db.commit()
            return result

    def accounts(self):
        with self.sessions() as db:
            db.query(PreferenceReceipt).filter(PreferenceReceipt.expires <= time.time()).delete()
            db.commit()
            legacy = db.query(User.uuid).filter(User.preferences.notin_(["{}", ""]))
            pending = db.query(InteractionPreference.user_id).filter(
                InteractionPreference.character_id == CHARACTER, InteractionPreference.has_pending == 1
            )
            return [key for (key,) in legacy.union(pending)]

    def isolate(self, uid):
        with self.sessions() as db:
            db.execute(text("BEGIN IMMEDIATE"))
            user = db.get(User, uid)
            state = load(db, uid)
            damaged = False
            if user and user.preferences and user.preferences != "{}":
                old = decode(user.preferences)
                damaged = old is None
                if state.revision == "0":
                    state.pending = candidates(old or {})
                    state.advance()
                    save(db, uid, state)
                user.preferences = "{}"
            db.commit()
            return state, damaged

    def complete_candidate(self, uid, state, key, outcome):
        with self.sessions() as db:
            db.execute(text("BEGIN IMMEDIATE"))
            if load(db, uid).revision != state.revision:
                return False
            if outcome in ("accepted", "rejected", "BLOCKED"):
                state.set_value(key, state.pending[key] if outcome == "accepted" else None)
            else:
                state.failures[key] = outcome
            state.advance()
            save(db, uid, state)
            db.commit()
            return True
