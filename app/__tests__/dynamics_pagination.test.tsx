import React from 'react';
import { act, create, type ReactTestRenderer } from 'react-test-renderer';
import { Alert, BackHandler, FlatList, Pressable, Text, TextInput, TouchableOpacity } from 'react-native';
import DynamicsScreen from '../features/dynamics/DynamicsScreen';
import { SettingsHeader } from '../shared/ui/SettingsHeader';
import { THEMES } from '../shared/ui/theme';
import { createDynamic, getDynamics } from '../features/dynamics/dynamics';

jest.mock('react-native', () => ({
  Alert: { alert: jest.fn() }, BackHandler: { addEventListener: jest.fn() },
  ActivityIndicator: 'ActivityIndicator', FlatList: 'FlatList', Image: 'Image',
  KeyboardAvoidingView: 'KeyboardAvoidingView', Platform: { OS: 'android' },
  Pressable: 'Pressable', RefreshControl: 'RefreshControl', StyleSheet: { create: (styles: unknown) => styles },
  Text: 'Text', TextInput: 'TextInput', TouchableOpacity: 'TouchableOpacity', View: 'View',
}));
jest.mock('react-native-safe-area-context', () => ({ useSafeAreaInsets: () => ({ top: 0, bottom: 0 }) }));
jest.mock('../features/dynamics/dynamics', () => ({ getDynamics: jest.fn(), createDynamic: jest.fn() }));

const backListeners: (() => boolean)[] = [];
const dispatchBack = () => [...backListeners].reverse().some(listener => listener());
beforeEach(() => {
  jest.clearAllMocks();
  backListeners.length = 0;
  (BackHandler.addEventListener as jest.Mock).mockImplementation((_event, listener) => {
    backListeners.push(listener);
    return { remove: () => { const index = backListeners.indexOf(listener); if (index >= 0) backListeners.splice(index, 1); } };
  });
});

it('列表到底后保留首页并追加下一页，末页停止请求', async () => {
  const post = {
    author_type: 'user', author_id: 'alice', author_name: 'Alice', owner_user_id: 'alice',
    visibility: 'private', image_refs: [], source_type: 'user', source_id: null, allow_comment: true,
    memory_policy: null, memory_status: null, memory_error: null, reply_status: null, reply_error: null,
    status: 'published', created_at: null, updated_at: null, comment_count: 0,
  };
  jest.mocked(getDynamics)
    .mockResolvedValueOnce({ items: [{ ...post, id: '2', content: '新动态', cursor: 'b' }], has_more: true, next_cursor: 'b' })
    .mockResolvedValueOnce({ items: [{ ...post, id: '1', content: '旧动态', cursor: 'a' }], has_more: false, next_cursor: null });
  const markRead = jest.fn().mockResolvedValue(undefined);
  let tree!: ReactTestRenderer;
  await act(async () => {
    tree = create(<DynamicsScreen session={{ username: 'alice', token: 'token', serverUrl: 'https://test' }}
      markRead={markRead} onClose={jest.fn()} />);
  });
  const list = () => tree.root.findByType(FlatList).props;
  expect(list().data).toHaveLength(1);
  await act(async () => { await list().onEndReached(); });
  expect(getDynamics).toHaveBeenLastCalledWith('alice', 'token', 20, 'b');
  expect(list().data.map((item: { content: string }) => item.content)).toEqual(['新动态', '旧动态']);
  await act(async () => { await list().onEndReached(); });
  expect(getDynamics).toHaveBeenCalledTimes(2);
  expect(markRead).toHaveBeenCalledTimes(1);
  act(() => tree.unmount());
});


it('动态加载未完成时仍可使用页头返回', async () => {
  jest.mocked(getDynamics).mockImplementationOnce(() => new Promise(() => {}));
  const onClose = jest.fn();
  let tree!: ReactTestRenderer;
  await act(async () => {
    tree = create(<DynamicsScreen session={{ username: 'alice', token: 'token', serverUrl: 'https://test' }}
      markRead={jest.fn()} onClose={onClose} />);
  });
  const back = tree.root.findAllByType(Pressable).find(node => node.props.accessibilityLabel === '返回')!;
  await act(async () => back.props.onPress());
  expect(onClose).toHaveBeenCalledTimes(1);
  await act(async () => tree.unmount());
});


it('编辑草稿时系统返回先确认，继续编辑保留草稿，确认只回列表', async () => {
  jest.mocked(getDynamics).mockResolvedValueOnce({ items: [], has_more: false, next_cursor: null });
  const onClose = jest.fn();
  let tree!: ReactTestRenderer;
  await act(async () => { tree = create(<DynamicsScreen session={{ username: 'alice', token: 'token', serverUrl: 'https://test' }}
    markRead={jest.fn()} onClose={onClose} />); });
  await act(async () => tree.root.findAllByType(TouchableOpacity).find(n => n.props.accessibilityLabel === '发布新动态')!.props.onPress());
  await act(async () => tree.root.findByType(TextInput).props.onChangeText('尚未发布的草稿'));
  await act(async () => { expect(dispatchBack()).toBe(true); });
  expect(onClose).not.toHaveBeenCalled();
  expect(Alert.alert).toHaveBeenLastCalledWith('退出编辑', expect.any(String), expect.any(Array));
  const actions = (Alert.alert as jest.Mock).mock.calls.at(-1)[2];
  expect(actions[0]).toMatchObject({ text: '继续编辑', style: 'cancel' });
  await act(async () => actions[0].onPress?.());
  expect(tree.root.findByType(TextInput).props.value).toBe('尚未发布的草稿');
  await act(async () => { dispatchBack(); });
  await act(async () => (Alert.alert as jest.Mock).mock.calls.at(-1)[2][1].onPress());
  expect(tree.root.findAllByType(TextInput)).toHaveLength(0);
  expect(onClose).not.toHaveBeenCalled();
  await act(async () => { expect(dispatchBack()).toBe(true); });
  expect(onClose).toHaveBeenCalledTimes(1);
  await act(async () => tree.unmount());
  expect(dispatchBack()).toBe(false);
});

it('发布请求未完成时系统返回不会退出或弹出放弃草稿确认', async () => {
  jest.mocked(getDynamics).mockResolvedValueOnce({ items: [], has_more: false, next_cursor: null });
  jest.mocked(createDynamic).mockImplementationOnce(() => new Promise(() => {}));
  const onClose = jest.fn();
  let tree!: ReactTestRenderer;
  await act(async () => { tree = create(<DynamicsScreen session={{ username: 'alice', token: 'token', serverUrl: 'https://test' }}
    markRead={jest.fn()} onClose={onClose} />); });
  await act(async () => tree.root.findAllByType(TouchableOpacity).find(n => n.props.accessibilityLabel === '发布新动态')!.props.onPress());
  await act(async () => tree.root.findByType(TextInput).props.onChangeText('待发布'));
  const publish = tree.root.findAllByType(TouchableOpacity).find(n => n.findAllByType(Text).some(t => t.props.children === '发布'))!;
  await act(async () => { void publish.props.onPress(); });
  await act(async () => { expect(dispatchBack()).toBe(true); });
  expect(createDynamic).toHaveBeenCalledWith('alice', 'token', '待发布');
  expect(onClose).not.toHaveBeenCalled();
  expect(Alert.alert).not.toHaveBeenCalled();
  expect(tree.root.findByType(TextInput).props.value).toBe('待发布');
  await act(async () => tree.unmount());
});


it.each(['light', 'dark'] as const)('%s 模式下动态列表与设置页返回按钮颜色一致', async mode => {
  jest.mocked(getDynamics).mockResolvedValueOnce({ items: [], has_more: false, next_cursor: null });
  let tree!: ReactTestRenderer;
  let header!: ReactTestRenderer;
  await act(async () => {
    tree = create(<DynamicsScreen session={{ username: 'alice', token: 'token', serverUrl: 'https://test' }}
      markRead={jest.fn()} onClose={jest.fn()} theme={THEMES[mode]} />);
    header = create(<SettingsHeader title="设置" theme={THEMES[mode]} onBack={jest.fn()} />);
  });
  const color = (root: ReactTestRenderer) => {
    const text = root.root.findAllByType(Text).find(n => n.props.children === '返回')!;
    return Object.assign({}, ...text.props.style.filter(Boolean)).color;
  };
  expect(color(tree)).toBe(color(header));
  await act(async () => { tree.unmount(); header.unmount(); });
});
