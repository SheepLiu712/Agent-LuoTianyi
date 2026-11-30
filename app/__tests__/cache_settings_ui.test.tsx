import React from 'react';
import { act, create, type ReactTestRenderer } from 'react-test-renderer';
import { Alert, Modal, Text, TouchableOpacity, View } from 'react-native';
import CacheScreen from '../features/cache/CacheScreen';
import { activeCache } from '../features/cache/cache';

jest.mock('react-native', () => ({
  View: 'View', Text: 'Text', ScrollView: 'ScrollView', Modal: 'Modal',
  Pressable: 'Pressable', TouchableOpacity: 'TouchableOpacity',
  Alert: { alert: jest.fn() }, StyleSheet: { create: (v: unknown) => v },
  useWindowDimensions: () => ({ width: 360, height: 800 }),
}));
jest.mock('react-native-safe-area-context', () => ({ useSafeAreaInsets: () => ({ top: 24, bottom: 24 }) }));
jest.mock('../features/cache/cache', () => ({ activeCache: jest.fn() }));
let tree: ReactTestRenderer;
const close = jest.fn();
const cache = {
  username: 'test', server: 'test-server',
  stats: jest.fn(async () => ({ count: 1, database: 0, sizes: { image: 0, user_audio: 0, assistant_tts: 0 }, total: 0, limit: 512 })),
  setLimit: jest.fn(async () => {}),
  clear: jest.fn(async () => ({ count: 2, bytes: 1024, skipped: 0 })),
};
async function press(label: string) {
  const node = tree.root.findAll(n => n.props.accessibilityLabel === label && typeof n.type === 'string')[0];
  if (!node) throw new Error(`找不到按钮：${label}`);
  await act(async () => node.props.onPress());
}
beforeEach(async () => {
  jest.clearAllMocks();
  (activeCache as jest.Mock).mockReturnValue(cache);
  await act(async () => {
    tree = create(<CacheScreen onClose={close} />, { createNodeMock: () => ({
      measureInWindow: (callback: Function) => callback(120, 300, 180, 48),
    }) });
  });
});
afterEach(async () => { await act(async () => tree.unmount()); });

it('阈值使用下拉菜单，返回键只收起菜单，再次返回退出页面', async () => {
  await press('选择自动清理阈值');
  expect(Alert.alert).not.toHaveBeenCalled();
  expect(tree.root.findAllByType(Modal)).toHaveLength(1);
  await act(async () => tree.root.findByType(Modal).props.onRequestClose());
  expect(close).not.toHaveBeenCalled();
  expect(cache.setLimit).not.toHaveBeenCalled();
  expect(tree.root.findAll(n => n.props.accessibilityLabel === '256 MiB')).toHaveLength(0);
  await act(async () => tree.root.findByType(Modal).props.onRequestClose());
  expect(close).toHaveBeenCalledTimes(1);
});
it('点击空白取消阈值选择，重新选择后保存并刷新统计', async () => {
  await press('选择自动清理阈值');
  await press('收起下拉菜单');
  expect(cache.setLimit).not.toHaveBeenCalled();
  await press('选择自动清理阈值');
  await press('1024 MiB');
  expect(cache.setLimit).toHaveBeenCalledWith(1024);
  expect(cache.stats).toHaveBeenCalledTimes(2);
});
it('选择媒体规则不触发清理，点击清理并确认后才执行选定规则', async () => {
  await press('选择媒体清理规则');
  await press('超过3个月未使用');
  expect(cache.clear).not.toHaveBeenCalled();
  const clearButton = tree.root.findAllByType(TouchableOpacity).find(n =>
    n.findAllByType(Text).some(t => t.props.children === '清理'))!;
  await act(async () => clearButton.props.onPress());
  expect(cache.clear.mock.calls).toEqual([['older-3m']]);
  const confirm = (Alert.alert as jest.Mock).mock.calls[0][2][1];
  await act(async () => confirm.onPress());
  expect(cache.clear).toHaveBeenLastCalledWith('older-3m', true);
});


it('下拉展开时从无障碍树隐藏底层操作，收起后恢复', async () => {
  await press('选择媒体清理规则');
  const content = () => tree.root.findAllByType(View).find(node => node.props.importantForAccessibility)!;
  expect(content().props.importantForAccessibility).toBe('no-hide-descendants');
  expect(content().props.accessibilityElementsHidden).toBe(true);
  await act(async () => tree.root.findByType(Modal).props.onRequestClose());
  expect(content().props.importantForAccessibility).toBe('auto');
  expect(content().props.accessibilityElementsHidden).toBe(false);
});

it('等待清理确认时不能退出，取消后可正常返回且不执行清理', async () => {
  const clearButton = tree.root.findAllByType(TouchableOpacity).find(n =>
    n.findAllByType(Text).some(t => t.props.children === '清理'))!;
  await act(async () => clearButton.props.onPress());
  await act(async () => tree.root.findByType(Modal).props.onRequestClose());
  expect(close).not.toHaveBeenCalled();
  const cancel = (Alert.alert as jest.Mock).mock.calls[0][2][0];
  await act(async () => cancel.onPress());
  await act(async () => tree.root.findByType(Modal).props.onRequestClose());
  expect(close).toHaveBeenCalledTimes(1);
  expect(cache.clear.mock.calls).toEqual([['older-6m']]);
});
