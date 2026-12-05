import { Audio } from 'expo-av';
import * as FS from 'expo-file-system/legacy';
import { MobileCache, setActiveCache } from '../features/cache/cache';
import { getCachedHistory } from '../features/chat/getHistory';
import { VoicePlaybackManager } from '../features/chat/voice_playback_manager';
import { VoiceFileSystem } from './helpers/voice_filesystem';

jest.mock('expo-av', () => ({ Audio: { Sound: jest.fn() } }));
jest.mock('expo-file-system/legacy', () => jest.requireActual('./helpers/voice_filesystem').createVoiceFileSystem());
const fs = FS as unknown as VoiceFileSystem;
const originalFetch = global.fetch;
let sequence = 0;
let cache: MobileCache;
let statusFailure: Error | number | null;
let statusJson: unknown;
let requests: string[];

async function setup() {
  const owner = `media-review-${++sequence}`;
  requests = [];
  statusFailure = null;
  statusJson = { items: [
    { message_uuid: 'cached', purpose: 'user_audio', available: true, duration_ms: 4000 },
    { message_uuid: 'remote', purpose: 'user_audio', available: true, duration_ms: 5000 },
  ] };
  global.fetch = jest.fn(async (url: string) => {
    requests.push(url);
    if (url.endsWith('/media/status')) {
      if (statusFailure instanceof Error) throw statusFailure;
      return { ok: !statusFailure, status: statusFailure || 200, json: async () => statusJson };
    }
    if (url.includes('/history/state')) return { ok: true, status: 200,
      json: async () => ({ user_id: owner, history_epoch: 'epoch', latest_index: 2 }) };
    throw new Error(`非预期请求：${url}`);
  }) as unknown as typeof fetch;
  cache = new MobileCache('https://review', 'alice', 'token');
  setActiveCache(cache);
  await cache.activate();
  for (const [index, uuid] of ['cached', 'remote'].entries()) {
    await cache.event('message.committed', { history_epoch: 'epoch', item: {
      uuid, index: index + 1, source: 'user', type: 'audio', content: '[语音消息]',
      timestamp: '2026-01-01 00:00:00', media: [{ purpose: 'user_audio', available: true, duration_ms: 4000 }],
    } });
  }
  fs.put('file://recording.m4a', 'voice bytes');
  return cache.importFile('cached', 'user_audio', 'file://recording.m4a');
}

afterEach(() => {
  setActiveCache(null);
  global.fetch = originalFetch;
  jest.useRealTimers();
});

it('旧缓存语音从聊天播放后按实际使用时间保留，未决录音仍能本地播放', async () => {
  jest.useFakeTimers({ now: new Date(2026, 0, 1) });
  const uri = await setup();
  jest.setSystemTime(new Date(2026, 4, 1));
  const sound = Object.fromEntries(['loadAsync', 'playAsync', 'stopAsync', 'unloadAsync', 'setOnPlaybackStatusUpdate']
    .map(key => [key, jest.fn().mockResolvedValue(undefined)]));
  (Audio.Sound as unknown as jest.Mock).mockImplementation(() => sound);
  const player = new VoicePlaybackManager();
  player.useCache(cache);
  await player.cacheLocal('cached', uri);
  await player.play('cached', 'token');
  await player.stop();
  expect((await cache.clear('older-1m', true)).count).toBe(0);
  expect(fs.files.has(uri)).toBe(true);
  expect(sound.loadAsync).toHaveBeenCalledWith({ uri }, { shouldPlay: false }, false);
  await player.cacheLocal('pending-upload', 'file://recording.m4a');
  await player.play('pending-upload', 'token');
  await player.stop();
  expect(sound.loadAsync).toHaveBeenLastCalledWith({ uri: 'file://recording.m4a' }, { shouldPlay: false }, false);
  expect(requests.some(url => url.includes('/media/messages/'))).toBe(false);
});

it('媒体状态网络失败仍展示历史，本地语音可播放，远端状态保留为未知', async () => {
  const uri = await setup();
  statusFailure = new TypeError('Network request failed');
  const result = await getCachedHistory('alice', 'token', 20, -1);
  expect(result).toMatchObject({ startIndex: 0, historyConfirmed: true });
  expect(result.messages).toHaveLength(2);
  expect(result.messages.find(row => row.uuid === 'cached')).toMatchObject({ audioAvailable: true, audioLocalUri: uri });
  expect(result.messages.find(row => row.uuid === 'remote')?.audioAvailable).toBeUndefined();
  expect(result.warning).toContain('状态');
  expect(requests.some(url => url.includes('/media/messages/'))).toBe(false);
  const statusCall = (global.fetch as jest.Mock).mock.calls.find(([url]) => url.endsWith('/media/status'));
  expect(JSON.parse(statusCall![1].body).items).toEqual([{ message_uuid: 'remote', purpose: 'user_audio' }]);
});

it('完整本地语音不请求状态，保留历史时长且展示不刷新清理时间', async () => {
  jest.useFakeTimers({ now: new Date(2026, 0, 1) });
  await setup();
  await cache.importFile('remote', 'user_audio', 'file://recording.m4a');
  jest.setSystemTime(new Date(2026, 4, 1));
  statusFailure = new TypeError('Network request failed');
  const result = await getCachedHistory('alice', 'token', 20, -1);
  expect(result.messages).toHaveLength(2);
  expect(result.messages.every(row => row.audioAvailable && row.durationMs === 4000)).toBe(true);
  expect(requests.some(url => url.endsWith('/media/status'))).toBe(false);
  expect((await cache.clear('older-1m', true)).count).toBe(2);
});

it('同一未缓存媒体在一次状态请求中只出现一次', async () => {
  await setup();
  const page = await cache.history(20, -1);
  await cache.statuses([...page.items, ...page.items]);
  const statusCall = (global.fetch as jest.Mock).mock.calls.find(([url]) => url.endsWith('/media/status'));
  expect(JSON.parse(statusCall![1].body).items).toEqual([{ message_uuid: 'remote', purpose: 'user_audio' }]);
});

it.each([401, 409])('媒体状态请求返回 %s 时仍拒绝旧身份历史', async (status) => {
  await setup(); statusFailure = status;
  await expect(getCachedHistory('alice', 'token', 20, -1)).rejects.toThrow();
});

it('媒体状态格式损坏不能伪装成网络故障', async () => {
  await setup(); statusJson = { items: 'broken' };
  await expect(getCachedHistory('alice', 'token', 20, -1)).rejects.toThrow();
});
