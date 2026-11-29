/** 按服务端、用户和角色隔离的消息与媒体缓存。只有 chat.ready 后才开放。 */
import * as SQLite from "expo-sqlite";
import * as FS from "expo-file-system/legacy";
import * as Crypto from "expo-crypto";
import { addDebugTrace } from "../../utils/debug_trace";

export type Purpose = "image" | "user_audio" | "assistant_tts";
export type ClearMode = "older-6m" | "older-3m" | "older-1m" | "media" | "all";
export interface HistoryItem {
  uuid: string;
  index: number;
  source: string;
  type: string;
  content: string;
  timestamp: string;
  client_request_id?: string;
  media: { purpose: Purpose; available: boolean; duration_ms?: number }[];
  [key: string]: unknown;
}
type MediaRow = {
  uuid: string;
  purpose: Purpose;
  epoch: string;
  uri: string;
  touched: number;
};
type State = { user_id: string; history_epoch: string; latest_index: number };
export class CacheInvalidated extends Error {}
export class CacheNetworkError extends Error {}
export class MobileCache {
  private db!: SQLite.SQLiteDatabase;
  private directory = "";
  private epoch = "";
  private latest = 0;
  private closed = false;
  private activated = false;
  generation = 0;
  private resolveReady!: () => void;
  private rejectReady!: (error: Error) => void;
  readonly ready = new Promise<void>((resolve, reject) => {
    this.resolveReady = resolve;
    this.rejectReady = reject;
  });
  private controllers = new Set<AbortController>();
  private downloads = new Map<string, Promise<string>>();
  private pinned = new Map<string, number>();
  private queue: Promise<unknown> = Promise.resolve();
  private listeners = new Set<(all: boolean, reason: string) => void>();
  constructor(
    readonly server: string,
    readonly username: string,
    readonly token: string,
    readonly character = "luotianyi",
  ) {
    void this.ready.catch(() => undefined);
  }
  check(generation = this.generation) {
    if (this.closed || generation !== this.generation)
      throw new CacheInvalidated("缓存范围或请求已失效");
  }
  private serial<T>(work: () => Promise<T>): Promise<T> {
    const result = this.queue.then(work);
    this.queue = result.catch((error) => {
      addDebugTrace("cache", "operation failed", { error: String(error) });
    });
    return result;
  }
  private async request(path: string, body?: object) {
    this.check();
    const generation = this.generation;
    const controller = new AbortController();
    this.controllers.add(controller);
    try {
      const response = await fetch(this.server + path, {
        method: body ? "POST" : "GET",
        headers: {
          Authorization: `Bearer ${this.token}`,
          "Content-Type": "application/json",
        },
        body: body ? JSON.stringify(body) : undefined,
        signal: controller.signal,
      });
      this.check(generation);
      if (response.status === 401) {
        this.close();
        throw new Error("认证失效，请重新登录");
      }
      if (!response.ok)
        throw new Error(`请求失败（${response.status}），请刷新后重试`);
      return {
        json: async () => {
          try {
            const value = await response.json();
            this.check(generation);
            return value;
          } finally {
            this.controllers.delete(controller);
          }
        },
        blob: async () => {
          try {
            const value = await response.blob();
            this.check(generation);
            return value;
          } finally {
            this.controllers.delete(controller);
          }
        },
      };
    } catch (error) {
      this.controllers.delete(controller);
      if (error instanceof TypeError)
        throw new CacheNetworkError(String(error));
      throw error;
    }
  }
  async activate() {
    const generation = this.generation;
    return this.serial(async () => {
      try {
        this.check(generation);
        const state: State = await (
          await this.request(
            `/history/state?character_id=${encodeURIComponent(this.character)}`,
          )
        ).json();
        this.check();
        if (!this.activated) {
          const key = await Crypto.digestStringAsync(
            Crypto.CryptoDigestAlgorithm.SHA256,
            JSON.stringify([this.server, state.user_id, this.character]),
          );
          this.check();
          this.directory = `${FS.documentDirectory}chat_cache/${key}/`;
          await FS.makeDirectoryAsync(this.directory, { intermediates: true });
          this.check();
          this.db = SQLite.openDatabaseSync("cache.db", {}, this.directory);
          this.db.execSync(`PRAGMA journal_mode=WAL;
            CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS messages (uuid TEXT PRIMARY KEY, idx INTEGER UNIQUE, body TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS coverage (lo INTEGER, hi INTEGER);
            CREATE TABLE IF NOT EXISTS media (uuid TEXT, purpose TEXT, epoch TEXT, uri TEXT, touched REAL,
              PRIMARY KEY(uuid,purpose,epoch));
            CREATE TABLE IF NOT EXISTS pending (id TEXT PRIMARY KEY, epoch TEXT, body TEXT, receipt TEXT);
            INSERT OR IGNORE INTO settings VALUES ('limit','512');`);
          this.epoch = this.setting("epoch") || "";
          this.latest = Number(this.setting("latest") || 0);
          this.activated = true;
        }
        this.applyState(state);
        this.resolveReady();
      } catch (error) {
        throw error;
      }
    });
  }
  private setting(key: string) {
    return this.db.getFirstSync<{ value: string }>(
      "SELECT value FROM settings WHERE key=?",
      key,
    )?.value;
  }
  private set(key: string, value: string | number) {
    this.db.runSync(
      "INSERT OR REPLACE INTO settings VALUES (?,?)",
      key,
      String(value),
    );
  }
  private applyState(state: State) {
    const changed = this.epoch !== state.history_epoch;
    this.db.withTransactionSync(() => {
      if (changed) {
        this.db.execSync("DELETE FROM messages; DELETE FROM coverage;");
        this.generation++;
      }
      this.epoch = state.history_epoch;
      this.latest = changed
        ? state.latest_index
        : Math.max(this.latest, state.latest_index);
      this.set("epoch", this.epoch);
      this.set("latest", this.latest);
    });
    if (changed) this.listeners.forEach((listener) => listener(true, "epoch"));
  }
  private put(item: HistoryItem) {
    const occupied = this.db.getFirstSync<{ uuid: string }>(
      "SELECT uuid FROM messages WHERE idx=?",
      item.index,
    );
    if (occupied && occupied.uuid !== item.uuid)
      throw new Error("消息序号对应不同身份");
    const old = this.db.getFirstSync<{ idx: number }>(
      "SELECT idx FROM messages WHERE uuid=?",
      item.uuid,
    );
    if (old && old.idx !== item.index) throw new Error("消息序号发生变化");
    this.db.runSync(
      "INSERT OR REPLACE INTO messages VALUES (?,?,?)",
      item.uuid,
      item.index,
      JSON.stringify(item),
    );
  }
  private cover(lo: number, hi: number) {
    const ranges = this.db.getAllSync<{ lo: number; hi: number }>(
      "SELECT * FROM coverage",
    );
    ranges.push({ lo, hi });
    ranges.sort((a, b) => a.lo - b.lo);
    const merged: typeof ranges = [];
    for (const range of ranges) {
      const last = merged[merged.length - 1];
      if (last && range.lo <= last.hi) last.hi = Math.max(last.hi, range.hi);
      else merged.push({ ...range });
    }
    this.db.execSync("DELETE FROM coverage");
    merged.forEach((range) =>
      this.db.runSync("INSERT INTO coverage VALUES (?,?)", range.lo, range.hi),
    );
  }
  async event(type: string, payload: Record<string, unknown>) {
    await this.ready;
    this.check();
    if (type !== "message.committed" || payload.history_epoch !== this.epoch) {
      await this.activate();
      return;
    }
    const item = payload.item as HistoryItem;
    this.db.withTransactionSync(() => {
      this.put(item);
      this.cover(item.index - 1, item.index);
      this.latest = Math.max(this.latest, item.index);
      this.set("latest", this.latest);
    });
  }
  async history(count = 50, through = -1) {
    await this.ready;
    if (!Number.isInteger(count) || count < 1 || count > 200)
      throw new Error("分页数量必须为1～200");
    try {
      await this.activate();
    } catch (error) {
      if (!(error instanceof CacheNetworkError)) throw error;
      this.check();
      const items = this.db
        .getAllSync<{ body: string }>(
          "SELECT body FROM messages WHERE idx<=? ORDER BY idx DESC LIMIT ?",
          through < 0 ? this.latest : through,
          count,
        )
        .map((row) => JSON.parse(row.body) as HistoryItem)
        .reverse();
      return {
        items,
        boundary: items.length ? items[0].index - 1 : 0,
        generation: this.generation,
        warning: "同步失败，显示已有缓存；请手动重试",
      };
    }
    const generation = this.generation;
    const upper = through < 0 ? this.latest : through;
    while (true) {
      this.check(generation);
      const items = this.db
        .getAllSync<{
          body: string;
        }>(
          "SELECT body FROM messages WHERE idx<=? ORDER BY idx DESC LIMIT ?",
          upper,
          count,
        )
        .map((row) => JSON.parse(row.body) as HistoryItem);
      const lo = items.length === count ? items[items.length - 1].index - 1 : 0;
      let cursor = lo;
      const gaps: { lo: number; hi: number }[] = [];
      for (const range of this.db.getAllSync<{ lo: number; hi: number }>(
        "SELECT * FROM coverage WHERE hi>? AND lo<? ORDER BY lo",
        lo,
        upper,
      )) {
        if (range.lo > cursor)
          gaps.push({ lo: cursor, hi: Math.min(range.lo, upper) });
        cursor = Math.max(cursor, range.hi);
      }
      if (cursor < upper) gaps.push({ lo: cursor, hi: upper });
      const gap = gaps[gaps.length - 1];
      if (!gap)
        return {
          items: items.reverse(),
          boundary: items.length ? items[0].index - 1 : 0,
          generation,
        };
      const params = new URLSearchParams({
        protocol_version: "2",
        character_id: this.character,
        history_epoch: this.epoch,
        after_index: String(gap.lo),
        through_index: String(gap.hi),
        limit: String(Math.min(count, 50)),
        direction: "desc",
      });
      const page = await (await this.request(`/history?${params}`)).json();
      this.check(generation);
      if (page.history_epoch !== this.epoch)
        throw new CacheInvalidated("历史版本已改变");
      this.db.withTransactionSync(() => {
        page.items.forEach((item: HistoryItem) => this.put(item));
        this.cover(
          page.covered_range.after_index,
          page.covered_range.through_index,
        );
      });
    }
  }
  async statuses(items: HistoryItem[]) {
    const generation = this.generation;
    const queries: { message_uuid: string; purpose: Purpose }[] = [];
    const seen = new Set<string>();
    for (const item of items) {
      for (const media of item.media) {
        const key = JSON.stringify([item.uuid, media.purpose]);
        if (seen.has(key)) continue;
        seen.add(key);
        // 展示时检查文件完整性，不将状态查询记为实际使用。
        if (!await this.local(item.uuid, media.purpose, false))
          queries.push({ message_uuid: item.uuid, purpose: media.purpose });
        this.check(generation);
      }
    }
    this.check(generation);
    if (!queries.length) return [];
    const result = await (
      await this.request("/media/status", {
        character_id: this.character,
        history_epoch: this.epoch,
        items: queries,
      })
    ).json();
    this.check(generation);
    if (!Array.isArray(result?.items) || result.items.some((item: {
      message_uuid?: unknown; purpose?: unknown; available?: unknown; duration_ms?: unknown;
    } | null) => !item || typeof item.message_uuid !== 'string'
      || typeof item.purpose !== 'string'
      || !['image', 'user_audio', 'assistant_tts'].includes(item.purpose)
      || typeof item.available !== 'boolean'
      || (item.duration_ms !== undefined && item.duration_ms !== null
        && (typeof item.duration_ms !== 'number' || !Number.isFinite(item.duration_ms)
          || item.duration_ms < 0)))) {
      throw new Error('媒体状态响应格式错误');
    }
    return result.items as {
      message_uuid: string;
      purpose: Purpose;
      available: boolean;
      duration_ms?: number;
    }[];
  }
  async local(
    uuid: string,
    purpose: Purpose,
    touch = true,
  ): Promise<string | null> {
    await this.ready;
    this.check();
    const generation = this.generation;
    let row = this.db.getFirstSync<MediaRow>(
      "SELECT * FROM media WHERE uuid=? AND purpose=? AND epoch=?",
      uuid,
      purpose,
      this.epoch,
    );
    if (
      !row &&
      purpose === "assistant_tts" &&
      this.verifiedLegacyMessage(uuid, purpose)
    ) {
      row = this.db.getFirstSync<MediaRow>(
        "SELECT * FROM media WHERE uuid=? AND purpose=? ORDER BY touched DESC LIMIT 1",
        uuid,
        purpose,
      );
      // 旧版本 TTS 仅在正式 UUID 已由当前账号历史验证后导入，绝不扫描或清理旧目录。
      if (!row && /^[a-zA-Z0-9_-]+$/.test(uuid)) {
        const legacy = `${FS.documentDirectory}tts_output/${uuid}.wav`;
        if ((await FS.getInfoAsync(legacy)).exists) {
          this.check(generation);
          return this.importFile(uuid, purpose, legacy, true);
        }
      }
    }
    if (
      !row &&
      purpose === "user_audio" &&
      this.verifiedLegacyMessage(uuid, purpose) &&
      !this.setting(`legacy-user-audio:${uuid}`) &&
      /^[a-zA-Z0-9_-]+$/.test(uuid)
    ) {
      const legacy = `${FS.documentDirectory}voice_cache/${uuid}.m4a`;
      const info = await FS.getInfoAsync(legacy);
      this.check(generation);
      if (info.exists && !info.isDirectory) {
        return this.importFile(uuid, purpose, legacy, true);
      }
    }
    if (!row) return null;
    const exists = (await FS.getInfoAsync(row.uri)).exists;
    this.check(generation);
    if (!exists) return null;
    if (touch)
      this.db.runSync(
        "UPDATE media SET touched=? WHERE uri=?",
        Date.now(),
        row.uri,
      );
    return row.uri;
  }
  pin(uri: string) {
    this.pinned.set(uri, (this.pinned.get(uri) || 0) + 1);
  }
  async release(uri: string) {
    const count = this.pinned.get(uri) || 0;
    if (count <= 1) this.pinned.delete(uri);
    else this.pinned.set(uri, count - 1);
    if (!this.closed) await this.enforceLimit();
  }
  private verifiedLegacyMessage(uuid: string, purpose: Purpose) {
    const row = this.db.getFirstSync<{ body: string }>(
      "SELECT body FROM messages WHERE uuid=?",
      uuid,
    );
    if (!row) return false;
    const item = JSON.parse(row.body) as HistoryItem;
    return purpose === "assistant_tts"
      ? item.source === "agent"
      : item.source === "user" &&
          item.type === "audio" &&
          item.media.some((media) => media.purpose === "user_audio");
  }
  async importFile(
    uuid: string,
    purpose: Purpose,
    source: string,
    legacyImport = false,
  ) {
    const generation = this.generation;
    await this.ready;
    return this.serial(async () => {
      this.check(generation);
      if (legacyImport) {
        if (!this.verifiedLegacyMessage(uuid, purpose))
          throw new CacheInvalidated("旧语音身份已失效");
        const existing = this.db.getFirstSync<MediaRow>(
          "SELECT * FROM media WHERE uuid=? AND purpose=? AND epoch=?",
          uuid,
          purpose,
          this.epoch,
        );
        if (existing) return existing.uri;
        if (purpose === "user_audio" && this.setting(`legacy-user-audio:${uuid}`))
          throw new CacheInvalidated("旧语音已经迁移");
      }
      const name = await Crypto.digestStringAsync(
        Crypto.CryptoDigestAlgorithm.SHA256,
        `${this.epoch}:${uuid}:${purpose}`,
      );
      this.check(generation);
      const uri = `${this.directory}${name}.${purpose === "user_audio" ? "m4a" : purpose === "assistant_tts" ? "wav" : "img"}`;
      if (source !== uri) {
        const temp = `${uri}.copy-${generation}`;
        try {
          await FS.copyAsync({ from: source, to: temp });
          this.check(generation);
          await FS.moveAsync({ from: temp, to: uri });
          try {
            this.check(generation);
          } catch (error) {
            if (purpose !== "assistant_tts")
              await FS.deleteAsync(uri, { idempotent: true });
            throw error;
          }
        } finally {
          await FS.deleteAsync(temp, { idempotent: true });
        }
      }
      this.check(generation);
      this.db.withTransactionSync(() => {
        this.db.runSync(
          "INSERT OR REPLACE INTO media VALUES (?,?,?,?,?)",
          uuid,
          purpose,
          this.epoch,
          uri,
          Date.now(),
        );
        if (legacyImport && purpose === "user_audio") this.set(`legacy-user-audio:${uuid}`, "imported");
      });
      return uri;
    });
  }
  async saveTts(uuid: string, base64: string) {
    await this.ready;
    const generation = this.generation;
    return this.serial(async () => {
      this.check(generation);
      const name = await Crypto.digestStringAsync(
        Crypto.CryptoDigestAlgorithm.SHA256,
        `${this.epoch}:${uuid}:assistant_tts`,
      );
      this.check(generation);
      const uri = `${this.directory}${name}.wav`;
      await FS.writeAsStringAsync(uri, base64, {
        encoding: FS.EncodingType.Base64,
      });
      this.check(generation);
      this.db.runSync(
        "INSERT OR REPLACE INTO media VALUES (?,?,?,?,?)",
        uuid,
        "assistant_tts",
        this.epoch,
        uri,
        Date.now(),
      );
      return uri;
    });
  }
  async media(uuid: string, purpose: Purpose) {
    await this.ready;
    const key = `${uuid}:${purpose}`;
    const existing = this.downloads.get(key);
    if (existing) {
      const uri = await existing;
      this.pin(uri);
      return uri;
    }
    const generation = this.generation;
    const operation = (async () => {
      const local = await this.local(uuid, purpose);
      if (local) {
        this.check(generation);
        this.pin(local);
        return local;
      }
      const response = await this.request(
        `/media/messages/${encodeURIComponent(uuid)}/${purpose}?character_id=${encodeURIComponent(this.character)}&history_epoch=${this.epoch}`,
      );
      const blob = await response.blob();
      this.check(generation);
      const base64 = await new Promise<string>((resolve, reject) => {
        const reader = new FileReader();
        reader.onerror = () => reject(new Error("媒体读取失败"));
        reader.onloadend = () => resolve(String(reader.result).split(",")[1]);
        reader.readAsDataURL(blob);
      });
      const temp = `${this.directory}download-${Date.now()}-${Math.random()}.tmp`;
      try {
        this.check(generation);
        await FS.writeAsStringAsync(temp, base64, {
          encoding: FS.EncodingType.Base64,
        });
        this.check(generation);
        const uri = await this.importFile(uuid, purpose, temp);
        this.check(generation);
        this.pin(uri);
        await this.enforceLimit();
        return uri;
      } finally {
        await FS.deleteAsync(temp, { idempotent: true });
      }
    })();
    this.downloads.set(key, operation);
    try {
      return await operation;
    } finally {
      this.downloads.delete(key);
    }
  }
  async prepare(type: string, id: string, payload: Record<string, unknown>) {
    if (!["user_text", "user_image", "user_voice"].includes(type)) return;
    await this.ready;
    this.check();
    payload.history_epoch = this.epoch;
    const body = JSON.stringify({ type, payload });
    const old = this.db.getFirstSync<{ epoch: string; body: string }>(
      "SELECT epoch,body FROM pending WHERE id=?",
      id,
    );
    if (old && (old.epoch !== this.epoch || old.body !== body))
      throw new Error("发送请求标识与原内容冲突");
    this.db.runSync(
      "INSERT OR IGNORE INTO pending VALUES (?,?,?,NULL)",
      id,
      this.epoch,
      body,
    );
  }
  async confirm(id: string, receipt: Record<string, unknown>) {
    await this.ready;
    this.check();
    this.db.runSync(
      "UPDATE pending SET receipt=? WHERE id=?",
      JSON.stringify(receipt),
      id,
    );
    const pending = this.db.getFirstSync<{ body: string }>(
      "SELECT body FROM pending WHERE id=?",
      id,
    );
    if (pending && typeof receipt.message_uuid === "string") {
      const request = JSON.parse(pending.body);
      if (
        request.type === "user_image" &&
        typeof request.payload.image_client_path === "string"
      ) {
        const path = request.payload.image_client_path;
        if ((await FS.getInfoAsync(path)).exists) {
          await this.importFile(receipt.message_uuid, "image", path);
          await this.trim();
        }
      }
    }
  }
  async trim() {
    await this.enforceLimit();
  }
  subscribe(listener: (all: boolean, reason: string) => void) {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  }
  async stats() {
    await this.ready;
    this.check();
    const generation = this.generation;
    const sizes = { image: 0, user_audio: 0, assistant_tts: 0 };
    for (const row of this.db.getAllSync<MediaRow>("SELECT * FROM media")) {
      const info = await FS.getInfoAsync(row.uri);
      this.check(generation);
      if (info.exists) sizes[row.purpose] += info.size;
    }
    let database = 0;
    for (const suffix of ["", "-wal", "-shm"]) {
      const info = await FS.getInfoAsync(`${this.directory}cache.db${suffix}`);
      if (info.exists) database += info.size;
    }
    this.check(generation);
    return {
      sizes,
      database,
      total: database + Object.values(sizes).reduce((a, b) => a + b, 0),
      limit: Number(this.setting("limit")),
      count: this.db.getFirstSync<{ n: number }>(
        "SELECT COUNT(*) n FROM messages",
      )!.n,
    };
  }
  async setLimit(mib: number) {
    await this.ready;
    if (![256, 512, 1024, 2048].includes(mib)) throw new Error("容量选项无效");
    this.check();
    this.set("limit", mib);
    await this.enforceLimit();
  }
  private async enforceLimit() {
    return this.serial(async () => {
      const stats = await this.stats();
      let excess =
        stats.sizes.image + stats.sizes.user_audio - stats.limit * 1024 ** 2;
      for (const row of this.db.getAllSync<MediaRow>(
        "SELECT * FROM media WHERE purpose!='assistant_tts' ORDER BY touched",
      )) {
        if (excess <= 0) break;
        if (this.pinned.has(row.uri)) continue;
        const info = await FS.getInfoAsync(row.uri);
        this.check();
        await FS.deleteAsync(row.uri, { idempotent: true });
        this.db.runSync("DELETE FROM media WHERE uri=?", row.uri);
        if (info.exists) excess -= info.size;
      }
    });
  }
  async clear(mode: ClearMode, apply = false) {
    await this.ready;
    this.check();
    const boundary = this.latest;
    if (apply) {
      this.generation++;
      for (const c of this.controllers) c.abort();
      await Promise.allSettled([...this.downloads.values()]);
    }
    return this.serial(async () => {
      this.check();
      const cutoff = calendarCutoff(mode);
      let bytes = 0,
        skipped = 0,
        count = 0;
      for (const row of this.db.getAllSync<MediaRow>(
        "SELECT * FROM media WHERE purpose!='assistant_tts'",
      )) {
        if (row.touched >= cutoff) continue;
        if (this.pinned.has(row.uri)) {
          skipped++;
          continue;
        }
        const info = await FS.getInfoAsync(row.uri);
        if (info.exists) bytes += info.size;
        count++;
        if (apply) {
          await FS.deleteAsync(row.uri, { idempotent: true });
          this.db.runSync("DELETE FROM media WHERE uri=?", row.uri);
        }
      }
      if (apply && mode === "all")
        this.db.withTransactionSync(() => {
          this.db.runSync("DELETE FROM messages WHERE idx<=?", boundary);
          this.db.runSync("DELETE FROM coverage WHERE hi<=?", boundary);
          this.db.runSync(
            "UPDATE coverage SET lo=? WHERE lo<?",
            boundary,
            boundary,
          );
        });
      if (apply)
        this.listeners.forEach((listener) => listener(mode === "all", "clear"));
      return {
        bytes,
        count,
        skipped,
        cutoff,
        apply,
        notice: "不清理天依 TTS 缓存及必要索引，不删除服务端内容",
      };
    });
  }
  close() {
    if (this.closed) return;
    this.closed = true;
    this.generation++;
    for (const c of this.controllers) c.abort();
    this.rejectReady(new CacheInvalidated("已退出登录"));
  }
}
export function calendarCutoff(mode: ClearMode, now = new Date()) {
  if (mode === "media" || mode === "all") return Infinity;
  const month = Number(mode.slice(6, -1));
  const date = new Date(now);
  const day = date.getDate();
  date.setDate(1);
  date.setMonth(date.getMonth() - month);
  date.setDate(
    Math.min(
      day,
      new Date(date.getFullYear(), date.getMonth() + 1, 0).getDate(),
    ),
  );
  return date.getTime();
}
let active: MobileCache | null = null;
export function setActiveCache(cache: MobileCache | null) {
  if (active !== cache) active?.close();
  active = cache;
}
export function activeCache() {
  if (!active) throw new Error("必须在线登录后才能访问缓存");
  return active;
}
