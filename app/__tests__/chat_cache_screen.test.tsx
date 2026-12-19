import React from 'react';
import { act, create, ReactTestRenderer } from 'react-test-renderer';
import { TouchableOpacity, FlatList } from 'react-native';
import { MessageItem } from '../features/chat/ChatBubbles';
import { ChatScreen } from '../features/chat/ChatScreen';
import { useHistoryLogic } from '../features/chat/useHistoryLogic';

jest.mock('react-native', () => ({
  View: 'View', Text: 'Text', TouchableOpacity: 'TouchableOpacity',
  ActivityIndicator: 'ActivityIndicator', FlatList: 'FlatList',
  StyleSheet: { create: (value: unknown) => value },
  Keyboard: { addListener: () => ({ remove() {} }), dismiss() {} },
}));
jest.mock('react-native-safe-area-context', () => ({ useSafeAreaInsets: () => ({ top: 0, bottom: 0 }) }));
jest.mock('../features/chat/ChatBubbles', () => ({ MessageItem: () => null }));
jest.mock('../features/chat/VoiceInputBar', () => ({ VoiceInputBar: () => null }));
jest.mock('../features/chat/VoiceRecordingOverlay', () => ({ VoiceRecordingOverlay: () => null }));
jest.mock('../features/chat/useHistoryLogic', () => ({ useHistoryLogic: jest.fn() }));

it('全部清理后空列表不自动下载，用户显式加载后恢复分页', async () => {
  const loadHistory = jest.fn().mockResolvedValue(undefined);
  (useHistoryLogic as jest.Mock).mockReturnValue({ loadHistory, historyLoading: false });
  const chat = { autoHistory: false, cacheReady: true, messages: [], voiceInput: {}, scrollIntents: [] } as any;
  let root!: ReactTestRenderer;
  let footer!: ReactTestRenderer;
  const list = () => root.root.findByType(FlatList).props;
  await act(async () => {
    root = create(<ChatScreen chat={chat} session={{ username: 'test', token: 'token' } as any} theme={{} as any} topOffset={0} />);
  });
  const dragToHistory = async (y: number) => {
    await act(async () => {
      list().onScrollBeginDrag();
      list().onScroll({ nativeEvent: { contentOffset: { y }, contentSize: { height: 400 } } });
      list().onScrollEndDrag();
    });
    await act(async () => list().onEndReached({ distanceFromEnd: 0 }));
  };
  await dragToHistory(100);
  expect(loadHistory).not.toHaveBeenCalled();
  await act(async () => {
    const Footer = root.root.findByType(FlatList).props.ListFooterComponent;
    footer = create(<Footer />);
  });
  await act(async () => footer.root.findByType(TouchableOpacity).props.onPress());
  expect(loadHistory).toHaveBeenCalledTimes(1);
  await dragToHistory(150);
  expect(loadHistory).toHaveBeenCalledTimes(2);
  await act(async () => { footer.unmount(); root.unmount(); });
});

// 聊天记录仅展示消息内容；头像入口位于菜单和设置页。
it.each([true, false])('聊天消息不附带双方头像（isUser=%s）', async (isUser) => {
  (useHistoryLogic as jest.Mock).mockReturnValue({ loadHistory: jest.fn(), historyLoading: false });
  const message = { uuid: 'message', isUser, type: 'text', text: '你好' };
  const chat = { autoHistory: false, cacheReady: true, messages: [message], voiceInput: {}, scrollIntents: [] } as any;
  let root!: ReactTestRenderer;
  await act(async () => {
    root = create(<ChatScreen chat={chat} session={{ username: 'test', token: 'token' } as any} theme={{} as any} topOffset={0} />);
  });
  const row = root.root.findByType(FlatList).props.renderItem({ item: message });
  expect(row.type).toBe(MessageItem);
  expect(row.props.message).toBe(message);
  await act(async () => root.unmount());
});
