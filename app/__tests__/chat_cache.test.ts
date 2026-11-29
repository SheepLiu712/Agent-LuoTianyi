import * as FS from "expo-file-system/legacy";
import { VoicePlaybackManager } from "../features/chat/voice_playback_manager";
import {
  MobileCache,
  CacheInvalidated,
  calendarCutoff,
} from "../features/cache/cache";
import { VoiceFileSystem } from "./helpers/voice_filesystem";
jest.mock("expo-av", () => ({ Audio: { Sound: jest.fn() } }));
jest.mock("expo-file-system/legacy", () =>
  jest.requireActual("./helpers/voice_filesystem").createVoiceFileSystem(),
);
const fs = FS as unknown as VoiceFileSystem;

it("升级按已验证身份导入旧语音，保留原件和索引，清理后不复活", async () => {
  const server = backend();
  let cache = server.make();
  await cache.activate();
  const uuid = `legacy-${++sequence}`;
  const source = `${FS.documentDirectory}voice_cache/${uuid}.m4a`;
  const index = `${FS.documentDirectory}voice_cache/index.json`;
  fs.put(source, "old voice");
  const unknown = `${FS.documentDirectory}voice_cache/upload-without-receipt.m4a`;
  fs.put(unknown, "unverified recording");
  fs.put(index, JSON.stringify({ [uuid]: 123 }));
  const originalIndex = fs.files.get(index)!.data.toString();
  expect(await cache.local(uuid, "user_audio")).toBeNull();
  await cache.event("message.committed", {
    history_epoch: "epoch",
    item: {
      uuid,
      index: 101,
      source: "user",
      type: "audio",
      media: [{ purpose: "user_audio", available: false }],
    },
  });
  const uri = await cache.local(uuid, "user_audio");
  expect(fs.files.get(uri!)?.data.toString()).toBe("old voice");
  expect(server.calls.some((url) => url.includes("/media/messages/"))).toBe(
    false,
  );
  cache.close();
  cache = server.make();
  await cache.activate();
  expect(await cache.local(uuid, "user_audio")).toBe(uri);
  await cache.clear("media", true);
  expect(await cache.local(uuid, "user_audio")).toBeNull();
  cache.close();
  cache = server.make();
  await cache.activate();
  expect(await cache.local(uuid, "user_audio")).toBeNull();
  await cache.clear("all", true);
  await cache.event("message.committed", {
    history_epoch: "epoch",
    item: {
      uuid,
      index: 101,
      source: "user",
      type: "audio",
      media: [{ purpose: "user_audio", available: false }],
    },
  });
  expect(await cache.local(uuid, "user_audio")).toBeNull();
  server.replace();
  await cache.activate();
  await cache.event("message.committed", {
    history_epoch: "replacement",
    item: {
      uuid,
      index: 101,
      source: "user",
      type: "audio",
      media: [{ purpose: "user_audio", available: false }],
    },
  });
  expect(await cache.local(uuid, "user_audio")).toBeNull();
  expect(fs.files.get(source)?.data.toString()).toBe("old voice");
  expect(fs.files.get(index)?.data.toString()).toBe(originalIndex);
  expect(fs.files.get(unknown)?.data.toString()).toBe("unverified recording");
  cache.close();
  const other = backend().make();
  await other.activate();
  expect(await other.local(uuid, "user_audio")).toBeNull();
  other.close();
});

it("旧语音复制失败可重试，清理或账号关闭使迟到迁移失效", async () => {
  for (const interrupt of ["failure", "clear", "close"]) {
    const cache = backend().make();
    await cache.activate();
    const uuid = `interrupted-${++sequence}`;
    const source = `${FS.documentDirectory}voice_cache/${uuid}.m4a`;
    fs.put(source, "original");
    await cache.event("message.committed", {
      history_epoch: "epoch",
      item: {
        uuid,
        index: 101,
        source: "user",
        type: "audio",
        media: [{ purpose: "user_audio", available: true }],
      },
    });
    const copy = fs.copyAsync.getMockImplementation()!;
    let entered!: () => void;
    const started = new Promise<void>((resolve) => {
      entered = resolve;
    });
    let resume!: () => void;
    const gate = new Promise<void>((resolve) => {
      resume = resolve;
    });
    fs.copyAsync.mockImplementationOnce(async (args) => {
      entered();
      await gate;
      if (interrupt === "failure") throw new Error("disk full");
      await copy(args);
    });
    const pending = cache.local(uuid, "user_audio");
    const rejected = expect(pending).rejects.toThrow();
    await started;
    const clearing = interrupt === "clear" ? cache.clear("all", true) : null;
    if (interrupt === "close") cache.close();
    resume();
    await rejected;
    if (clearing) await clearing;
    expect(fs.files.get(source)?.data.toString()).toBe("original");
    if (interrupt === "failure")
      expect(await cache.local(uuid, "user_audio")).not.toBeNull();
    cache.close();
  }
});

it("旧TTS只关联角色消息，清理及历史换版保留文件与索引", async () => {
  const server = backend();
  const cache = server.make();
  await cache.activate();
  const uuid = `tts-upgrade-${++sequence}`;
  const source = `${FS.documentDirectory}tts_output/${uuid}.wav`;
  const index = `${FS.documentDirectory}tts_output/index.json`;
  fs.put(source, "old TTS");
  fs.put(index, '{"untouched":true}');
  expect(await cache.local(uuid, "assistant_tts")).toBeNull();
  await cache.event("message.committed", {
    history_epoch: "epoch",
    item: { uuid, index: 101, source: "user", type: "text", media: [] },
  });
  expect(await cache.local(uuid, "assistant_tts")).toBeNull();
  await cache.event("message.committed", {
    history_epoch: "epoch",
    item: { uuid, index: 101, source: "agent", type: "text", media: [] },
  });
  const uri = await cache.local(uuid, "assistant_tts");
  expect(fs.files.get(uri!)?.data.toString()).toBe("old TTS");
  await cache.clear("all", true);
  expect(await cache.local(uuid, "assistant_tts")).toBe(uri);
  server.replace();
  await cache.activate();
  expect(await cache.local(uuid, "assistant_tts")).toBeNull();
  await cache.event("message.committed", {
    history_epoch: "replacement",
    item: { uuid, index: 101, source: "agent", type: "text", media: [] },
  });
  expect(await cache.local(uuid, "assistant_tts")).toBe(uri);
  expect(fs.files.get(source)?.data.toString()).toBe("old TTS");
  expect(fs.files.get(index)?.data.toString()).toBe('{"untouched":true}');
  cache.close();
});
let sequence = 0;
function backend() {
  const user = `user-${++sequence}`;
  let epoch = "epoch";
  let latest = 100;
  const calls: string[] = [];
  const fetcher = jest.fn(async (url: string) => {
    calls.push(url);
    const query = new URL(url);
    const json =
      query.pathname === "/history/state"
        ? { user_id: user, history_epoch: epoch, latest_index: latest }
        : query.pathname === "/media/status"
          ? { items: [] }
          : (() => {
              const hi = Number(query.searchParams.get("through_index"));
              const after = Number(query.searchParams.get("after_index"));
              const lo = Math.max(
                after,
                hi - Number(query.searchParams.get("limit")),
              );
              return {
                history_epoch: epoch,
                items: Array.from({ length: hi - lo }, (_, i) => ({
                  uuid: `m${lo + i + 1}`,
                  index: lo + i + 1,
                  source: "agent",
                  type: "text",
                  content: `message ${lo + i + 1}`,
                  timestamp: "2026-11-29 10:00:00",
                  media: [],
                })),
                covered_range: { after_index: lo, through_index: hi },
              };
            })();
    return { ok: true, status: 200, json: async () => json };
  });
  global.fetch = fetcher as unknown as typeof fetch;
  const make = () => new MobileCache("https://test", "alice", "token");
  return {
    make,
    calls,
    fetcher,
    setLatest: (value: number) => {
      latest = value;
    },
    replace: () => {
      epoch = "replacement";
    },
  };
}
it("重启只检查摘要，新增消息仅抓缺口，翻页保留稳定边界", async () => {
  const server = backend();
  let cache = server.make();
  await cache.activate();
  const page = await cache.history(50);
  expect(page.items[0].index).toBe(51);
  expect(page.boundary).toBe(50);
  cache.close();
  cache = server.make();
  await cache.activate();
  await cache.history(50);
  expect(
    server.calls.filter((url) => new URL(url).pathname === "/history"),
  ).toHaveLength(1);
  server.setLatest(105);
  expect((await cache.history(50)).items.at(-1)?.index).toBe(105);
  const request = server.calls
    .filter((url) => new URL(url).pathname === "/history")
    .at(-1)!;
  expect(new URL(request).searchParams.get("after_index")).toBe("100");
  expect((await cache.history(50, 50)).items[0].index).toBe(1);
  cache.close();
});
it.each(["media", "all", "older-1m", "older-3m", "older-6m"] as const)(
  "清理%s先预览，确认后仍保留TTS与发送身份",
  async (mode) => {
    const server = backend();
    const cache = server.make();
    await cache.activate();
    await cache.history();
    await cache.prepare("user_text", "request", { message: "pending" });
    fs.put("file://image", "image");
    const now = jest
      .spyOn(Date, "now")
      .mockReturnValue(Date.now() - 400 * 86400000);
    const image = await cache.importFile("m100", "image", "file://image");
    const tts = await cache.saveTts(
      "m100",
      Buffer.from("tts").toString("base64"),
    );
    now.mockRestore();
    expect((await cache.clear(mode)).count).toBe(1);
    expect(fs.files.has(image)).toBe(true);
    expect((await cache.clear(mode, true)).count).toBe(1);
    expect(fs.files.has(image)).toBe(false);
    expect(fs.files.get(tts)?.data.toString()).toBe("tts");
    await expect(
      cache.prepare("user_text", "request", { message: "changed" }),
    ).rejects.toThrow("冲突");
    cache.close();
  },
);
it("清理前的历史响应不能回填，清理后的实时消息仍能保存", async () => {
  const server = backend();
  const cache = server.make();
  await cache.activate();
  let release!: () => void;
  let started!: () => void;
  const waiting = new Promise<void>((resolve) => {
    release = resolve;
  });
  const requested = new Promise<void>((resolve) => {
    started = resolve;
  });
  const original = global.fetch;
  global.fetch = (async (url: any, options: any) => {
    const response = await original(url, options);
    if (new URL(String(url)).pathname === "/history") {
      started();
      return {
        ...response,
        json: async () => {
          await waiting;
          return response.json();
        },
      };
    }
    return response;
  }) as typeof fetch;
  const history = cache.history();
  const rejected = expect(history).rejects.toBeInstanceOf(CacheInvalidated);
  await requested;
  await cache.clear("all", true);
  release();
  await rejected;
  expect((await cache.stats()).count).toBe(0);
  await cache.event("message.committed", {
    history_epoch: "epoch",
    item: {
      uuid: "new",
      index: 101,
      source: "user",
      type: "text",
      content: "new",
      timestamp: "2026-11-29 10:00:00",
      media: [],
    },
  });
  expect((await cache.stats()).count).toBe(1);
  cache.close();
});
it("历史替换和退出登录隔离旧结果，TTS文件保持原样", async () => {
  const server = backend();
  const cache = server.make();
  await cache.activate();
  await cache.history();
  const tts = await cache.saveTts("m100", "dHRz");
  server.replace();
  await cache.activate();
  expect((await cache.stats()).count).toBe(0);
  expect(fs.files.has(tts)).toBe(true);
  expect(await cache.local("m100", "assistant_tts")).toBeNull();
  await cache.history();
  expect(await cache.local("m100", "assistant_tts")).toBe(tts);
  cache.close();
  await expect(cache.history()).rejects.toThrow("失效");
});
it("按本地日历月回退到月末，不按消息年龄清理", () => {
  expect(
    new Date(calendarCutoff("older-1m", new Date(2026, 2, 31, 12))).getDate(),
  ).toBe(28);
});
it("渲染只查询用户语音状态，播放才下载且第二次复用缓存", async () => {
  const server = backend();
  const cache = server.make();
  await cache.activate();
  const voice = {
    uuid: "voice",
    index: 101,
    source: "user",
    type: "audio",
    content: "[语音消息]",
    timestamp: "2026-11-29 10:00:00",
    media: [{ purpose: "user_audio" as const, available: true }],
  };
  await cache.event("message.committed", {
    history_epoch: "epoch",
    item: voice,
  });
  const original = global.fetch;
  let downloads = 0;
  global.fetch = (async (url: any, options: any) => {
    if (String(url).includes("/media/messages/")) {
      downloads++;
      return {
        ok: true,
        status: 200,
        blob: async () => new Blob(["voice bytes"]),
      };
    }
    if (String(url).endsWith("/media/status"))
      return {
        ok: true,
        status: 200,
        json: async () => ({
          items: [
            { message_uuid: "voice", purpose: "user_audio", available: true },
          ],
        }),
      };
    return original(url, options);
  }) as typeof fetch;
  const originalReader = global.FileReader;
  global.FileReader = class {
    result = "";
    onloadend?: () => void;
    readAsDataURL(blob: Blob) {
      void blob.arrayBuffer().then((bytes) => {
        this.result =
          "data:audio/mp4;base64," + Buffer.from(bytes).toString("base64");
        this.onloadend?.();
      });
    }
  } as unknown as typeof FileReader;
  try {
    expect((await cache.statuses([voice]))[0].available).toBe(true);
    expect(downloads).toBe(0);
    const path = await cache.media("voice", "user_audio");
    expect(fs.files.get(path)?.data.toString()).toBe("voice bytes");
    expect((await cache.clear("media", true)).skipped).toBe(1);
    await cache.release(path);
    const again = await cache.media("voice", "user_audio");
    expect(again).toBe(path);
    expect(downloads).toBe(1);
    await cache.release(again);
    const player = new VoicePlaybackManager();
    player.useCache(cache);
    // 聊天气泡首次播放会登记本地路径，清理后同一气泡必须能够重新下载。
    await player.cacheLocal("voice", path);
    expect(await player.ensureCached("voice", "token")).toBe(path);
    await cache.release(path);
    await cache.clear("media", true);
    const restored = await player.ensureCached("voice", "token");
    expect(downloads).toBe(2);
    expect(fs.files.get(restored)?.data.toString()).toBe("voice bytes");
    await cache.release(restored);
  } finally {
    global.FileReader = originalReader;
    cache.close();
  }
});
