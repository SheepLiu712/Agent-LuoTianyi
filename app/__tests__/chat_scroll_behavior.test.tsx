import React from 'react';
import { AppState, FlatList, TouchableOpacity } from 'react-native';
import { act, create, type ReactTestRenderer } from 'react-test-renderer';
import { ChatScreen } from '../features/chat/ChatScreen';
import { VoiceInputBar } from '../features/chat/VoiceInputBar';
import { useChatLogic } from '../features/chat/useChatLogic';
import { useVoiceInput } from '../features/chat/useVoiceInput';
import { NetworkClient, type ConnectCallbacks } from '../features/chat/connection/network_client';
import { MessageProcessor } from '../features/chat/message_processor';
import { getCachedHistory } from '../features/chat/getHistory';
import { activeCache, MobileCache } from '../features/cache/cache';
import { launchImageLibraryAsync } from 'expo-image-picker';
import { THEMES } from '../shared/ui/theme';
import type { ChatMessage } from '../types/chat';

const mockScrollToOffset = jest.fn();
const mockScrollToIndex = jest.fn();
jest.mock('react-native', () => {
  const React = jest.requireActual<typeof import('react')>('react');
  return {
    View: 'View', Text: 'Text', TouchableOpacity: 'TouchableOpacity', ActivityIndicator: 'ActivityIndicator',
    FlatList: React.forwardRef((_props, ref) => {
      React.useImperativeHandle(ref, () => ({ scrollToOffset: mockScrollToOffset, scrollToIndex: mockScrollToIndex }));
      return null;
    }),
    StyleSheet: { create: (styles: unknown) => styles },
    Alert: { alert: jest.fn() },
    Keyboard: { addListener: () => ({ remove() {} }), dismiss() {} },
    AppState: { addEventListener: jest.fn(() => ({ remove() {} })) },
  };
});
jest.mock('react-native-safe-area-context', () => ({ useSafeAreaInsets: () => ({ top: 0, bottom: 0 }) }));
jest.mock('expo-file-system/legacy', () => ({}));
jest.mock('expo-image-picker', () => ({ launchImageLibraryAsync: jest.fn() }));
jest.mock('../shared/character/live2d_helper', () => ({ setExpression: jest.fn() }));
jest.mock('../features/chat/ChatBubbles', () => ({ MessageItem: () => null }));
jest.mock('../features/chat/VoiceInputBar', () => ({ VoiceInputBar: () => null }));
jest.mock('../features/chat/VoiceRecordingOverlay', () => ({ VoiceRecordingOverlay: () => null }));
jest.mock('../features/chat/useVoiceInput', () => ({ useVoiceInput: jest.fn() }));
jest.mock('../features/chat/connection/network_client', () => ({ NetworkClient: jest.fn() }));
jest.mock('../features/chat/message_processor', () => ({ MessageProcessor: jest.fn() }));
jest.mock('../features/chat/getHistory', () => ({ getCachedHistory: jest.fn() }));
jest.mock('../features/cache/cache', () => ({
  CacheInvalidated: class extends Error {},
  MobileCache: jest.fn(),
  activeCache: jest.fn(),
  setActiveCache: jest.fn(),
}));
jest.mock('../features/chat/voice_playback_manager', () => ({ voicePlaybackManager: {
  useCache: jest.fn(), stop: jest.fn().mockResolvedValue(undefined),
  cacheLocal: jest.fn().mockResolvedValue('file://cached.m4a'),
} }));

const session = { username: 'user', token: 'token' } as React.ComponentProps<typeof ChatScreen>['session'];
const webview = { current: null };
const message = (uuid: string): ChatMessage => ({ uuid, type: 'text', content: uuid, isUser: false });
const page = (messages: ChatMessage[], startIndex = 2) => ({ messages, startIndex, historyConfirmed: true });
const loadPage = jest.mocked(getCachedHistory);
const uploadStatus = jest.fn();
let root: ReactTestRenderer;
let chat: ReturnType<typeof useChatLogic>;
let callbacks: ConnectCallbacks;
let cacheListeners: Set<(all: boolean, reason: string) => void>;

function Harness() {
  chat = useChatLogic(webview, session.username, session.token, 'luotianyi');
  return <ChatScreen key={chat.historyRevision} chat={chat} session={session} theme={THEMES.light} topOffset={0} />;
}

const list = () => root.root.findByType(FlatList).props;
const input = () => root.root.findByType(VoiceInputBar).props;
const uuids = () => (list().data as ChatMessage[]).map(({ uuid }) => uuid);
const badge = () => root.root.findAllByType(TouchableOpacity);
const ready = () => callbacks.onChatReady?.({ characterId: 'luotianyi', interactionId: 'ready' });
const scrollTo = (y: number, height = 400, viewportHeight = 300) => list().onScroll({
  nativeEvent: { contentOffset: { y }, contentSize: { height }, layoutMeasurement: { height: viewportHeight } },
});
const nextFrame = () => new Promise<void>((resolve) => requestAnimationFrame(() => resolve()));
const badgeLabel = () => badge()[0].findByType('Text' as React.ElementType).props.children.join('');
const reachOlderEdge = (distanceFromEnd = 0) => list().onEndReached?.({ distanceFromEnd });

async function pressHistoryFooter() {
  const Footer = list().ListFooterComponent;
  let footer!: ReactTestRenderer;
  await act(async () => { footer = create(<Footer />); });
  await act(async () => footer.root.findByType(TouchableOpacity).props.onPress());
  await act(async () => footer.unmount());
}

async function finishLayout() {
  const header = list().ListHeaderComponent;
  expect(header).toBeTruthy();
  expect(list().maintainVisibleContentPosition).toBeUndefined();
  // 模拟原生完成新内容布局，同一布局事件重复投递也只执行一次。
  await act(async () => {
    header.props.onLayout();
    header.props.onLayout();
    expect(mockScrollToOffset).not.toHaveBeenCalled();
    await nextFrame();
  });
}

async function firstPage() {
  await act(async () => ready());
  expect(uuids()).toEqual(['latest', 'first']);
  expect(mockScrollToOffset).not.toHaveBeenCalled();
  await finishLayout();
  expect(mockScrollToOffset).toHaveBeenCalledTimes(1);
  expect(mockScrollToOffset).toHaveBeenCalledWith({ offset: 0, animated: false });
  mockScrollToOffset.mockClear();
  loadPage.mockClear();
}

beforeEach(async () => {
  jest.clearAllMocks();
  cacheListeners = new Set();
  const cache = {
    activate: jest.fn().mockResolvedValue(undefined),
    subscribe: jest.fn((listener) => {
      cacheListeners.add(listener);
      return () => cacheListeners.delete(listener);
    }),
  };
  jest.mocked(MobileCache).mockReturnValue(cache as unknown as MobileCache);
  jest.mocked(activeCache).mockReturnValue(cache as unknown as MobileCache);
  loadPage.mockReset().mockResolvedValue(page([message('first'), message('latest')]));
  jest.mocked(NetworkClient).mockImplementation(() => ({
    connectWs: (_u: string, _t: string, _c: string, cb: ConnectCallbacks) => { callbacks = cb; },
    disconnectWs: jest.fn(),
    reconnectWs: async () => { ready(); return true; },
  }) as unknown as NetworkClient);
  jest.mocked(MessageProcessor).mockImplementation((_network, feedback) => ({
    onAgentMessage: feedback.emitAgentMessage,
    stop: jest.fn(), sendTypingEvent: jest.fn(), sendText: jest.fn(), sendVoice: jest.fn(),
    sendImage: jest.fn(), sendImageSelecting: jest.fn(), stopLocalTts: jest.fn().mockResolvedValue(undefined),
    queueLength: jest.fn(() => 0), onServerAudioFinished: jest.fn(),
  }) as unknown as MessageProcessor);
  jest.mocked(useVoiceInput).mockImplementation((options) => ({
    onUploadStatus: uploadStatus,
    pressOut: () => options.onRecordingCommitted({ uploadId: 'voice', localUri: 'file://voice.m4a', durationMs: 1000 }),
  }) as unknown as ReturnType<typeof useVoiceInput>);
  await act(async () => { root = create(<React.StrictMode><Harness /></React.StrictMode>); });
});

afterEach(async () => {
  await act(async () => root.unmount());
  expect(mockScrollToIndex).not.toHaveBeenCalled();
});

it.each(['text', 'image', 'audio', 'call'] as const)('贴底新增本地 %s 气泡后回底', async (type) => {
  await firstPage();
  await act(async () => scrollTo(20));
  if (type === 'text') {
    await act(async () => input().onInputChange('文本'));
    await act(async () => input().onSendText());
  } else if (type === 'image') {
    jest.mocked(launchImageLibraryAsync).mockResolvedValueOnce({
      canceled: false, assets: [{ uri: 'file://picture.jpg', width: 10, height: 10, mimeType: 'image/jpeg' }],
    });
    await act(async () => input().onSendImage());
  } else if (type === 'audio') {
    await act(async () => input().pressOut());
  } else {
    await act(async () => chat.addLocalCallRecord({ ...message('call'), isUser: true, type: 'call', callId: 'call' }));
  }
  expect(list().data[0]).toMatchObject({ isUser: true, type });
  expect(mockScrollToOffset).not.toHaveBeenCalled();
  await finishLayout();
  expect(mockScrollToOffset).toHaveBeenCalledTimes(1);
  expect(mockScrollToOffset).toHaveBeenCalledWith({ offset: 0, animated: false });
});

it('贴底只跟随首次可见的天依气泡，同标识分片和隐藏消息不重复滚动', async () => {
  await firstPage();
  await act(async () => callbacks.onAgentMessage?.({ uuid: 'reply', text: '实时回复' }));
  await finishLayout();
  await act(async () => {
    callbacks.onAgentMessage?.({ uuid: 'reply', audio: 'file://reply.wav' });
    callbacks.onAgentMessage?.({ uuid: 'hidden', text: '隐藏', display_in_chat: false });
    callbacks.onAgentMessage?.({ uuid: 'state-only' });
  });
  expect(uuids()).toEqual(['reply', 'latest', 'first']);
  expect(list().data[0].audioAvailable).toBe(true);
  expect(list().ListHeaderComponent).toBeNull();
  expect(mockScrollToOffset).toHaveBeenCalledTimes(1);
  expect(mockScrollToOffset).toHaveBeenCalledWith({ offset: 0, animated: false });
});

it('翻阅历史时同批实时回复和系统提示累加未读，点击后平滑回底', async () => {
  await firstPage();
  await act(async () => scrollTo(150));
  await act(async () => {
    callbacks.onAgentMessage?.({ uuid: 'reply', text: '实时回复' });
    callbacks.onAgentMessage?.({ uuid: 'reply', text: '重复投递' });
    callbacks.onError?.('系统提示');
  });
  expect(list().maintainVisibleContentPosition).toEqual({ minIndexForVisible: 0 });
  expect(mockScrollToOffset).not.toHaveBeenCalled();
  expect(badgeLabel()).toBe('有 2 条新消息 ↓');
  await act(async () => badge()[0].props.onPress());
  expect(badge()).toHaveLength(0);
  await finishLayout();
  expect(mockScrollToOffset).toHaveBeenCalledWith({ offset: 0, animated: true });
  await act(async () => scrollTo(0));
  await act(async () => scrollTo(150));
  expect(badge()).toHaveLength(0);
});

it.each([0, 1])('用户打断手动回底后恢复未读提示（动画期间新增 %d 条）', async (count) => {
  await firstPage();
  await act(async () => scrollTo(150));
  await act(async () => callbacks.onAgentMessage?.({ uuid: 'before', text: '原有未读' }));
  await act(async () => badge()[0].props.onPress());
  await finishLayout();
  await act(async () => {
    scrollTo(90);
    if (count) callbacks.onAgentMessage?.({ uuid: 'during', text: '动画中收到' });
  });
  expect(badge()).toHaveLength(0);
  expect(list().ListHeaderComponent).toBeNull();
  expect(mockScrollToOffset.mock.calls).toEqual([[{ offset: 0, animated: true }]]);
  await act(async () => list().onScrollBeginDrag());
  expect(badgeLabel()).toBe(`有 ${1 + count} 条新消息 ↓`);
});

it('翻阅历史时发送关闭锚定，晚到的最近页同步不能取消待执行的回底', async () => {
  await firstPage();
  await act(async () => scrollTo(150));
  expect(list().maintainVisibleContentPosition).toEqual({ minIndexForVisible: 0 });
  let release!: (result: Awaited<ReturnType<typeof getCachedHistory>>) => void;
  loadPage.mockImplementationOnce(() => new Promise((resolve) => { release = resolve; }));
  await act(async () => ready());
  await act(async () => input().onInputChange('主动发送'));
  await act(async () => input().onSendText());
  const earlierLayout = list().ListHeaderComponent;
  expect(list().maintainVisibleContentPosition).toBeUndefined();
  await act(async () => release(page([message('latest'), message('synced')])));
  expect(uuids().slice(1)).toEqual(['synced', 'latest', 'first']);
  await act(async () => { earlierLayout.props.onLayout(); await nextFrame(); });
  expect(mockScrollToOffset).toHaveBeenCalledTimes(1);
  expect(mockScrollToOffset).toHaveBeenCalledWith({ offset: 0, animated: false });
});

it('连续回复及发送已提交时，先排队的布局帧仍能回底', async () => {
  await firstPage();
  const frames: FrameRequestCallback[] = [];
  const frame = jest.spyOn(globalThis, 'requestAnimationFrame').mockImplementation((callback) => frames.push(callback));
  try {
    await act(async () => callbacks.onAgentMessage?.({ uuid: 'one', text: '第一句' }));
    await act(async () => list().ListHeaderComponent.props.onLayout());
    for (const uuid of ['two', 'three', 'four']) {
      await act(async () => callbacks.onAgentMessage?.({ uuid, text: '后续回复' }));
      await act(async () => list().ListHeaderComponent.props.onLayout());
    }
    await act(async () => chat.addLocalCallRecord({ ...message('call'), isUser: true, type: 'call', callId: 'call' }));
    await act(async () => frames.shift()?.(0));
    expect(mockScrollToOffset.mock.calls).toEqual([[{ offset: 0, animated: false }]]);
    expect(list().ListHeaderComponent).toBeNull();
    expect(uuids().slice(0, 5)).toEqual(['call', 'four', 'three', 'two', 'one']);
  } finally {
    frame.mockRestore();
  }
});

describe.each(['foreground', 'reconnect'] as const)('%s 最近页同步', (trigger) => {
  it.each([[0, false], [0, true], [150, false], [150, true]])(
    '在偏移 %d 保持阅读位置且不分页（新增 %s）', async (y, hasNew) => {
      await firstPage();
      await act(async () => scrollTo(y));
      loadPage.mockResolvedValueOnce(page(hasNew ? [message('latest'), message('synced')] : []));
      await act(async () => {
        if (trigger === 'reconnect') {
          ready();
        } else {
          const foreground = jest.mocked(AppState.addEventListener).mock.calls.at(-1)![1];
          foreground('background');
          foreground('active');
        }
      });
      expect(uuids()).toEqual(hasNew ? ['synced', 'latest', 'first'] : ['latest', 'first']);
      expect(list().maintainVisibleContentPosition).toEqual(y ? { minIndexForVisible: 0 } : undefined);
      expect(list().ListHeaderComponent).toBeNull();
      expect(list().onEndReached).toBeUndefined();
      expect(mockScrollToOffset).not.toHaveBeenCalled();
      expect(loadPage).toHaveBeenCalledTimes(1);
      expect(loadPage).toHaveBeenCalledWith('user', 'token', expect.any(Number), -1);
      expect(badge()).toHaveLength(0);
    },
  );
});

it.each([false, true])('滑动结束后迟到的边界回调仍可分页（有惯性 %s）', async (momentum) => {
  await firstPage();
  loadPage.mockResolvedValueOnce(page([message('older')], 0));
  await act(async () => { list().onScrollBeginDrag(); scrollTo(momentum ? 70 : 150); });
  await act(async () => list().onScrollEndDrag());
  if (momentum) {
    await act(async () => { list().onMomentumScrollBegin(); scrollTo(150); });
    await act(async () => list().onMomentumScrollEnd());
  }
  await act(async () => { reachOlderEdge(); reachOlderEdge(); });
  expect(loadPage).toHaveBeenCalledTimes(1);
  expect(loadPage).toHaveBeenCalledWith('user', 'token', expect.any(Number), 2);
  expect(uuids()).toEqual(['latest', 'first', 'older']);
  expect(list().maintainVisibleContentPosition).toEqual({ minIndexForVisible: 0 });
  expect(mockScrollToOffset).not.toHaveBeenCalled();
});

it.each(['edge-first', 'scroll-first'])('短列表的唯一边界回调可以在贴底阈值内分页（%s）', async (order) => {
  await firstPage();
  const height = 680;
  const viewportHeight = 600;
  const nearEdgeOffset = 20;
  const distanceFromEnd = height - viewportHeight - nearEdgeOffset;
  await act(async () => scrollTo(0, height, viewportHeight));
  await act(async () => list().onScrollBeginDrag());
  const scrollEvent = () => scrollTo(nearEdgeOffset, height, viewportHeight);
  const edgeEvent = () => reachOlderEdge(distanceFromEnd);
  const events = order === 'edge-first' ? [edgeEvent, scrollEvent] : [scrollEvent, edgeEvent];
  loadPage.mockResolvedValueOnce(page([message('older')], 0));
  await act(async () => events[0]());
  expect(loadPage).not.toHaveBeenCalled();
  await act(async () => events[1]());
  expect(loadPage).toHaveBeenCalledTimes(1);
  expect(loadPage).toHaveBeenCalledWith('user', 'token', expect.any(Number), 2);
  await act(async () => {
    scrollTo(60, height, viewportHeight);
    scrollTo(80, height, viewportHeight);
    list().onScrollEndDrag();
  });
  expect(loadPage).toHaveBeenCalledTimes(1);
  expect(uuids()).toEqual(['latest', 'first', 'older']);
});

it('正在拖动时最近页同步引起的锚点补偿不消耗旧页，继续朝历史端滑动后才分页', async () => {
  await firstPage();
  await act(async () => { list().onScrollBeginDrag(); scrollTo(150); });
  const previousEdgeHandler = list().onEndReached;
  loadPage.mockResolvedValueOnce(page([message('latest'), message('synced')]));
  await act(async () => ready());
  await act(async () => {
    scrollTo(200, 450);
    previousEdgeHandler({ distanceFromEnd: 0 });
    reachOlderEdge();
  });
  expect(loadPage).toHaveBeenCalledTimes(1);
  expect(loadPage).toHaveBeenLastCalledWith('user', 'token', expect.any(Number), -1);
  loadPage.mockResolvedValueOnce(page([message('older')], 0));
  await act(async () => { scrollTo(210, 450); list().onScrollEndDrag(); });
  await act(async () => reachOlderEdge());
  expect(loadPage).toHaveBeenCalledTimes(2);
  expect(loadPage).toHaveBeenLastCalledWith('user', 'token', expect.any(Number), 2);
  expect(uuids()).toEqual(['synced', 'latest', 'first', 'older']);
});

it('用户松手后同步完全重叠的最近页，迟到的边界回调仍可分页', async () => {
  await firstPage();
  await act(async () => { list().onScrollBeginDrag(); scrollTo(150); list().onScrollEndDrag(); });
  await act(async () => ready());
  expect(uuids()).toEqual(['latest', 'first']);
  loadPage.mockResolvedValueOnce(page([message('older')], 0));
  await act(async () => reachOlderEdge());
  expect(loadPage).toHaveBeenCalledTimes(2);
  expect(loadPage).toHaveBeenLastCalledWith('user', 'token', expect.any(Number), 2);
  expect(uuids()).toEqual(['latest', 'first', 'older']);
});

it.each(['clear', 'transfer'])('冷启动和 %s 重置后的非空首屏分别只定位一次', async (reset) => {
  await firstPage();
  await act(async () => scrollTo(150));
  loadPage.mockResolvedValueOnce(page([message('new-first')], 0));
  if (reset === 'clear') {
    await act(async () => { for (const listener of [...cacheListeners]) listener(true, 'clear'); });
    expect(uuids()).toEqual([]);
    expect(loadPage).not.toHaveBeenCalled();
    await pressHistoryFooter();
  } else {
    await act(async () => { expect(chat.pauseChatForDataTransfer()).toBe(true); });
    await act(async () => { expect(await chat.resumeChatAfterDataTransfer(true)).toBe(true); });
  }
  expect(uuids()).toEqual(['new-first']);
  expect(mockScrollToOffset).not.toHaveBeenCalled();
  await finishLayout();
  expect(mockScrollToOffset).toHaveBeenCalledTimes(1);
  expect(mockScrollToOffset).toHaveBeenCalledWith({ offset: 0, animated: false });
  expect(list().ListHeaderComponent).toBeNull();
});

it('迁移首屏请求失败后，下次重连重新加载首屏并完成定位', async () => {
  await firstPage();
  loadPage.mockRejectedValueOnce(new Error('首屏读取失败'));
  await act(async () => { expect(chat.pauseChatForDataTransfer()).toBe(true); });
  await act(async () => { await chat.resumeChatAfterDataTransfer(true); });
  expect(loadPage).toHaveBeenCalledTimes(1);
  expect(uuids()).toEqual([]);
  loadPage.mockResolvedValueOnce(page([message('imported')], 0));
  await act(async () => ready());
  expect(loadPage).toHaveBeenCalledTimes(2);
  expect(loadPage).toHaveBeenLastCalledWith('user', 'token', expect.any(Number), -1);
  expect(uuids()).toEqual(['imported']);
  await finishLayout();
  expect(mockScrollToOffset.mock.calls).toEqual([[{ offset: 0, animated: false }]]);
});

it.each([false, true])('在途迁移首屏完成后处理此前到达的恢复（首次失败 %s）', async (fail) => {
  await firstPage();
  let complete!: () => void;
  const imported = page([message('imported')], 0);
  loadPage.mockImplementationOnce(() => new Promise((resolve, reject) => {
    complete = () => {
      if (fail) reject(new Error('在途首屏读取失败'));
      else resolve(imported);
    };
  }));
  await act(async () => { expect(chat.pauseChatForDataTransfer()).toBe(true); });
  await act(async () => { await chat.resumeChatAfterDataTransfer(true); });
  await act(async () => ready());
  expect(loadPage).toHaveBeenCalledTimes(1);
  expect(uuids()).toEqual([]);
  if (fail) loadPage.mockResolvedValueOnce(imported);
  await act(async () => complete());
  expect(loadPage).toHaveBeenCalledTimes(fail ? 2 : 1);
  expect(loadPage).toHaveBeenLastCalledWith('user', 'token', expect.any(Number), -1);
  expect(uuids()).toEqual(['imported']);
  await finishLayout();
});

it('清缓存后手动加载得到离线空页，重连仍不下载历史', async () => {
  await firstPage();
  await act(async () => { for (const listener of [...cacheListeners]) listener(true, 'clear'); });
  loadPage.mockResolvedValueOnce({ ...page([], 0), historyConfirmed: false, warning: '离线，只能读取缓存' });
  await pressHistoryFooter();
  expect(loadPage).toHaveBeenCalledTimes(1);
  await act(async () => ready());
  expect(loadPage).toHaveBeenCalledTimes(1);
  expect(uuids()).toEqual([]);
});

it('清缓存后手动加载已到历史顶部，仅媒体提示仍允许后续重连同步', async () => {
  await firstPage();
  await act(async () => { for (const listener of [...cacheListeners]) listener(true, 'clear'); });
  loadPage.mockResolvedValueOnce({ ...page([message('restored')], 0), warning: '媒体状态查询失败' });
  await pressHistoryFooter();
  expect(uuids()).toEqual(['restored']);
  expect(loadPage).toHaveBeenCalledTimes(1);
  await finishLayout();
  mockScrollToOffset.mockClear();

  loadPage.mockResolvedValueOnce(page([message('restored'), message('synced')], 0));
  await act(async () => ready());
  expect(loadPage).toHaveBeenCalledTimes(2);
  expect(loadPage).toHaveBeenLastCalledWith('user', 'token', expect.any(Number), -1);
  expect(uuids()).toEqual(['synced', 'restored']);
  expect(mockScrollToOffset).not.toHaveBeenCalled();
});
