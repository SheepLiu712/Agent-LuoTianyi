import React from 'react';
import { act, create, type ReactTestRenderer } from 'react-test-renderer';
import { AppState } from 'react-native';
import { useChatLogic } from '../features/chat/useChatLogic';
import { NetworkClient, type ConnectCallbacks } from '../features/chat/connection/network_client';
import { MessageProcessor } from '../features/chat/message_processor';
import { getCachedHistory } from '../features/chat/getHistory';
import { activeCache } from '../features/cache/cache';

jest.mock('react-native', () => ({ AppState: { currentState: 'active', addEventListener: jest.fn(() => ({ remove: jest.fn() })) } }));
jest.mock('expo-image-picker', () => ({}));
jest.mock('expo-file-system/legacy', () => jest.requireActual('./helpers/voice_filesystem').createVoiceFileSystem());
jest.mock('../shared/character/live2d_helper', () => ({ setExpression: jest.fn() }));
jest.mock('../features/chat/useVoiceInput', () => {
  const voiceInput = { onUploadStatus: jest.fn() };
  return { useVoiceInput: () => voiceInput };
});
jest.mock('../features/chat/connection/network_client', () => ({ NetworkClient: jest.fn() }));
jest.mock('../features/chat/message_processor', () => ({ MessageProcessor: jest.fn() }));
jest.mock('../features/chat/voice_playback_manager', () => ({ voicePlaybackManager: { useCache: jest.fn(), stop: jest.fn().mockResolvedValue(undefined) } }));

let root: ReactTestRenderer;
let chat: ReturnType<typeof useChatLogic>;
let callbacks: ConnectCallbacks;
let latest: number;
let user: string;
let calls: string[];
let sequence = 0;
let delayedPage: (() => void) | undefined;
let holdPage = false;
const originalFetch = global.fetch;
const webview = { current: { injectJavaScript: jest.fn() } } as any;
const flush = () => new Promise<void>((resolve) => setImmediate(resolve));
function Harness({ name = user }: { name?: string }) { chat = useChatLogic(webview, name, 'token', 'luotianyi'); return null; }
async function settle() { await act(async () => { await flush(); await flush(); }); }
async function explicitHistory() {
  await act(async () => {
    const page = await getCachedHistory(user, 'token', 50, -1);
    page.valid?.();
    chat.addHistoryMessage(page.messages);
  });
}
beforeEach(async () => {
  jest.clearAllMocks();
  latest = 1; user = `reconnect-${++sequence}`; calls = []; delayedPage = undefined; holdPage = false;
  jest.mocked(NetworkClient).mockImplementation(() => ({ connectWs: (_u: string, _t: string, _c: string, cb: ConnectCallbacks) => { callbacks = cb; }, disconnectWs: jest.fn() }) as any);
  jest.mocked(MessageProcessor).mockImplementation((_network, feedback) => ({ onAgentMessage: feedback.emitAgentMessage, stop: jest.fn(), stopLocalTts: jest.fn().mockResolvedValue(undefined), setLocalAudioPath: jest.fn() }) as any);
  global.fetch = jest.fn(async (url: string) => {
    const query = new URL(url); calls.push(query.pathname);
    const body = query.pathname === '/history/state'
      ? { user_id: user, history_epoch: 'epoch', latest_index: latest }
      : (() => {
        const hi = Number(query.searchParams.get('through_index'));
        const lo = Number(query.searchParams.get('after_index'));
        return { history_epoch: 'epoch', covered_range: { after_index: lo, through_index: hi }, items: Array.from({ length: hi - lo }, (_, i) => ({ uuid: `${user}-${lo + i + 1}`, index: lo + i + 1, source: 'agent', type: 'text', content: `message ${lo + i + 1}`, media: [] })) };
      })();
    if (holdPage && query.pathname === '/history') await new Promise<void>((resolve) => { delayedPage = resolve; });
    return { ok: true, status: 200, json: async () => body } as Response;
  }) as typeof fetch;
  await act(async () => { root = create(<Harness />); });
  await act(async () => { callbacks.onChatReady?.({ characterId: 'luotianyi', interactionId: 'first' }); await flush(); });
  await explicitHistory();
});
afterEach(async () => { await act(async () => root.unmount()); global.fetch = originalFetch; });

it('同版本断线新增消息在重连后自动补齐，重复就绪不重复下载或显示', async () => {
  latest = 2;
  await act(async () => { callbacks.onChatReady?.({ characterId: 'luotianyi', interactionId: 'reconnect' }); await flush(); });
  await settle();
  expect(chat.messages.map((m) => m.uuid)).toEqual([`${user}-2`, `${user}-1`]);
  const pages = calls.filter((path) => path === '/history').length;
  await act(async () => { callbacks.onChatReady?.({ characterId: 'luotianyi', interactionId: 'again' }); await flush(); });
  await settle();
  expect(calls.filter((path) => path === '/history')).toHaveLength(pages);
  expect(chat.messages).toHaveLength(2);
});

it('连接未断开时返回前台也补页，连续前台事件合并检查', async () => {
  latest = 2;
  const foreground = jest.mocked(AppState.addEventListener).mock.calls[0]?.[1];
  expect(foreground).toBeDefined();
  const states = calls.filter((path) => path === '/history/state').length;
  await act(async () => { foreground?.('active'); foreground?.('active'); await flush(); });
  await settle();
  expect(chat.messages.map((m) => m.uuid)).toContain(`${user}-2`);
  expect(calls.filter((path) => path === '/history/state')).toHaveLength(states + 1);
});

it.each([
  ['foreground', false], ['foreground', true],
  ['reconnect', false], ['reconnect', true],
] as const)('%s 恢复时保持阅读位置，不因同步主动滚动（有新消息=%s）', async (trigger, hasNewMessages) => {
  latest = 3;
  await act(async () => {
    callbacks.onChatReady?.({ characterId: 'luotianyi', interactionId: 'before-background' });
    await flush();
  });
  await settle();
  // 首次加载的定位完成后，用户已在列表中选定自己的阅读位置。
  await act(async () => { await new Promise((resolve) => setTimeout(resolve, 20)); });
  const scrollToIndex = jest.fn();
  const scrollToOffset = jest.fn();
  Object.assign(chat.flatListRef, { current: { scrollToIndex, scrollToOffset } });
  const pagesBefore = calls.filter((path) => path === '/history').length;
  if (hasNewMessages) latest = 4;

  await act(async () => {
    if (trigger === 'foreground') {
      const onAppState = jest.mocked(AppState.addEventListener).mock.calls[0][1];
      onAppState('background');
      onAppState('active');
    } else {
      callbacks.onChatReady?.({ characterId: 'luotianyi', interactionId: 'restored' });
    }
    await flush();
  });
  await settle();
  await act(async () => { await new Promise((resolve) => setTimeout(resolve, 20)); });

  expect(chat.messages.map((message) => message.uuid)).toEqual(
    Array.from({ length: latest }, (_, index) => `${user}-${latest - index}`),
  );
  expect(calls.filter((path) => path === '/history')).toHaveLength(pagesBefore + Number(hasNewMessages));
  expect(scrollToIndex).not.toHaveBeenCalled();
  expect(scrollToOffset).not.toHaveBeenCalled();
});

it('全部清理后重连只查摘要，显式恢复后才再次自动补页', async () => {
  await act(async () => { await activeCache().clear('all', true); });
  const pages = calls.filter((path) => path === '/history').length;
  latest = 2;
  await act(async () => { callbacks.onChatReady?.({ characterId: 'luotianyi', interactionId: 'after-clear' }); await flush(); });
  await settle();
  expect(chat.messages).toEqual([]);
  expect(calls.filter((path) => path === '/history')).toHaveLength(pages);
  await explicitHistory();
  latest = 3;
  await act(async () => { callbacks.onChatReady?.({ characterId: 'luotianyi', interactionId: 'after-manual' }); await flush(); });
  await settle();
  expect(chat.messages.map((m) => m.uuid)).toContain(`${user}-3`);
});

it('补页期间清理后到达的旧响应不能恢复界面或数据库', async () => {
  latest = 2; holdPage = true;
  await act(async () => { callbacks.onChatReady?.({ characterId: 'luotianyi', interactionId: 'pending' }); await flush(); });
  expect(delayedPage).toBeDefined();
  await act(async () => { await activeCache().clear('all', true); delayedPage!(); await flush(); });
  await settle();
  expect(chat.messages).toEqual([]);
  expect((await activeCache().stats()).count).toBe(0);
});

it.each([2, 30])('最新索引为 %s 时最近页保持顺序且不越过在途实时消息', async (index) => {
  latest = index; holdPage = true;
  await act(async () => { callbacks.onChatReady?.({ characterId: 'luotianyi', interactionId: 'ordering' }); await flush(); });
  expect(delayedPage).toBeDefined();
  await act(async () => { callbacks.onAgentMessage?.({ uuid: 'realtime', text: 'new live reply' }); });
  await act(async () => { delayedPage!(); await flush(); });
  await settle();
  const expected = Array.from({ length: Math.min(index, 20) }, (_, i) => `${user}-${index - i}`);
  if (index > 20) expected.push(`${user}-1`);
  expect(chat.messages.map((message) => message.uuid)).toEqual(['realtime', ...expected]);
  await act(async () => { chat.addHistoryMessage([{ uuid: 'older', type: 'text', content: 'older', isUser: false, timestamp: 0 }]); });
  expect(chat.messages.map((message) => message.uuid)).toEqual(['realtime', ...expected, 'older']);
});

it('旧账号补页与就绪回调迟到不能写入新账号界面和缓存', async () => {
  latest = 2; holdPage = true;
  const oldCallbacks = callbacks;
  await act(async () => { callbacks.onChatReady?.({ characterId: 'luotianyi', interactionId: 'old' }); await flush(); });
  expect(delayedPage).toBeDefined();
  const release = delayedPage!;
  user = `reconnect-${++sequence}`; latest = 1; holdPage = false;
  await act(async () => { root.unmount(); root = create(<Harness />); });
  await act(async () => { callbacks.onChatReady?.({ characterId: 'luotianyi', interactionId: 'new' }); await flush(); });
  await explicitHistory();
  await act(async () => { release(); oldCallbacks.onChatReady?.({ characterId: 'luotianyi', interactionId: 'late-old' }); await flush(); });
  await settle();
  expect(chat.messages.map((message) => message.uuid)).toEqual([`${user}-1`]);
  expect((await activeCache().stats()).count).toBe(1);
});

it('首次摘要暂时失败后重连仍可完成缓存初始化', async () => {
  user = `reconnect-${++sequence}`;
  await act(async () => { root.unmount(); root = create(<Harness />); });
  jest.mocked(global.fetch).mockRejectedValueOnce(new Error('network unavailable'));
  await act(async () => { callbacks.onChatReady?.({ characterId: 'luotianyi', interactionId: 'failed' }); await flush(); });
  expect(chat.cacheReady).toBe(false);
  await act(async () => { callbacks.onChatReady?.({ characterId: 'luotianyi', interactionId: 'retry' }); await flush(); });
  await settle();
  expect(chat.cacheReady).toBe(true);
  await explicitHistory();
  expect(chat.messages.map((message) => message.uuid)).toContain(`${user}-1`);
});

it('摘要失败仍兑现等待期间已收到的新连接就绪事件', async () => {
  user = `reconnect-${++sequence}`;
  await act(async () => { root.unmount(); root = create(<Harness />); });
  let fail!: (error: Error) => void;
  jest.mocked(global.fetch).mockImplementationOnce(() => new Promise((_resolve, reject) => { fail = reject; }));
  await act(async () => { callbacks.onChatReady?.({ characterId: 'luotianyi', interactionId: 'pending-state' }); await flush(); });
  await act(async () => {
    callbacks.onChatReady?.({ characterId: 'luotianyi', interactionId: 'queued-retry' });
    fail(new Error('network unavailable'));
    await flush();
  });
  await settle();
  expect(chat.cacheReady).toBe(true);
  await explicitHistory();
  expect(chat.messages.map((message) => message.uuid)).toContain(`${user}-1`);
});
