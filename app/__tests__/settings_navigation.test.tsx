import React from 'react';
import { act, create, type ReactTestRenderer } from 'react-test-renderer';
import { BackHandler, Image, Pressable, Text, TouchableOpacity } from 'react-native';
import AsyncStorage from '@react-native-async-storage/async-storage';
import { useAvatars } from '../features/avatars/useAvatars';
import AvatarSettingsScreen from '../features/settings/AvatarSettingsScreen';
import { UserIdentity } from '../shared/ui/UserIdentity';
import MainScreen from '../shell/MainScreen';
import SettingsScreen from '../features/settings/SettingsScreen';
import { useDynamicsUnread } from '../features/dynamics/useDynamicsUnread';
import { COLOR_MODE_STORAGE_KEY } from '../shared/ui/theme';

jest.mock('@react-native-async-storage/async-storage', () => jest.requireActual('@react-native-async-storage/async-storage/jest/async-storage-mock'));

jest.mock('react-native', () => ({
  ActivityIndicator: 'ActivityIndicator', Image: 'Image', View: 'View', Text: 'Text',
  ScrollView: 'ScrollView', TouchableOpacity: 'TouchableOpacity', Pressable: 'Pressable',
  Platform: { OS: 'android', Version: 36, constants: {} }, Alert: { alert: jest.fn() },
  Keyboard: { dismiss: jest.fn() }, useColorScheme: () => 'light',
  useWindowDimensions: () => ({ width: 390, height: 844 }),
  BackHandler: { addEventListener: jest.fn(() => ({ remove: jest.fn() })) },
  Animated: { View: 'AnimatedView', Value: class { interpolate() { return 0; } setValue() {} },
    timing: () => ({ start: jest.fn() }) },
  Easing: { out: (v: unknown) => v, cubic: 0 }, PanResponder: { create: () => ({ panHandlers: {} }) },
  StyleSheet: { create: (v: unknown) => v, absoluteFillObject: {}, hairlineWidth: 1 },
}));
jest.mock('../features/avatars/useAvatars', () => ({ useAvatars: jest.fn() }));
jest.mock('expo-image-picker', () => ({ launchImageLibraryAsync: jest.fn() }));
jest.mock('../features/avatars/avatar_image', () => ({ prepareAvatar: jest.fn(), loadAvatarSource: jest.fn() }));
jest.mock('@expo/vector-icons/Feather', () => 'Feather');
jest.mock('react-native-safe-area-context', () => ({ useSafeAreaInsets: () => ({ top: 24, bottom: 24 }) }));
jest.mock('react-native-webview', () => ({ WebView: 'WebView' }));
jest.mock('expo-asset', () => ({ Asset: { loadAsync: async () => {} } }));
jest.mock('expo-constants', () => ({ expoConfig: {} }));
jest.mock('expo-clipboard', () => ({}));
jest.mock('../modules/call-audio/src/CallAudioModule', () => null);
jest.mock('../shell/notices/AppNotices', () => ({ usePageNotices: () => jest.fn() }));
jest.mock('../utils/debug_trace', () => ({ subscribeDebugTrace: () => () => {}, addDebugTrace: jest.fn() }));
jest.mock('../features/chat/ChatScreen', () => ({ ChatScreen: () => null }));
jest.mock('../features/chat/VoicePermissionNotice', () => ({ VoicePermissionNotice: () => null }));
jest.mock('../features/call/CallFailureBanner', () => ({ CallFailureBanner: () => null }));
jest.mock('../features/call/CallScreen', () => ({ CallScreen: () => null }));
jest.mock('../features/chat/useChatLogic', () => ({ useChatLogic: () => ({
  voiceInput: { leavePermissionPage: jest.fn(), cancelBySystem: async () => {} }, cacheReady: true,
}) }));
jest.mock('../features/dynamics/useDynamicsUnread', () => ({ useDynamicsUnread: jest.fn() }));
jest.mock('../features/call/useCallFeature', () => ({ useCallFeature: () => ({ state: { phase: 'IDLE' }, canStart: true }) }));
jest.mock('../features/call/call_audio/playback_progress', () => ({ createCallMouthBridge: () => ({}) }));
jest.mock('../features/settings/PreferencesScreen', () => ({ __esModule: true, default: 'PreferencesScreen' }));
jest.mock('../features/settings/ModelSettingsScreen', () => ({ __esModule: true, default: 'ModelSettingsScreen' }));
jest.mock('../features/account/AgreementScreen', () => ({ __esModule: true, default: 'AgreementScreen' }));
jest.mock('../features/cache/CacheScreen', () => ({ __esModule: true, default: 'CacheScreen' }));
jest.mock('../features/dynamics/DynamicsScreen', () => ({ __esModule: true, default: 'DynamicsScreen' }));
jest.mock('../features/data-transfer/DataTransferScreen', () => ({ DataTransferScreen: 'DataTransferScreen' }));

let tree: ReactTestRenderer;
const backListeners: (() => boolean)[] = [];
const refreshUnread = jest.fn();
function dispatchBack() {
  return [...backListeners].reverse().some(listener => listener());
}
const labels = () => tree.root.findAllByType(Text).map(n => n.props.children).flat(Infinity);
async function press(label: string) {
  const button = tree.root.findAll(n => n.type === TouchableOpacity || n.type === Pressable)
    .find(n => n.props.accessibilityLabel === label || n.findAllByType(Text).some(t => t.props.children === label));
  if (!button) throw new Error(`按钮不存在：${label}`);
  await act(async () => button.props.onPress());
}
beforeEach(async () => {
  jest.clearAllMocks();
  backListeners.length = 0;
  (useAvatars as jest.Mock).mockReturnValue({ user: 'data:image/png;base64,user', agent: null, ready: true,
    pending: false, syncing: false, error: null, check: jest.fn(async () => {}), save: jest.fn(async () => {}), retry: jest.fn(async () => {}) });
  (useDynamicsUnread as jest.Mock).mockReturnValue({ count: 3, hasUnread: true, refresh: refreshUnread });
  (BackHandler.addEventListener as jest.Mock).mockImplementation((_event, listener) => {
    backListeners.push(listener);
    return { remove: () => { const index = backListeners.indexOf(listener); if (index >= 0) backListeners.splice(index, 1); } };
  });
  await act(async () => { tree = create(<MainScreen session={{ username: '测试用户', token: 'token', serverUrl: 'https://test' }} onLogout={async () => {}} />); });
});
afterEach(async () => { await act(async () => tree.unmount()); });

it('菜单保留五个入口，用户身份取代旧标题，设置列表按指定顺序显示', async () => {
  const texts = labels();
  expect(texts).toContain('测试用户');
  expect(texts).not.toContain('菜单');
  expect(texts).not.toContain('洛天依 Agent');
  expect(texts.filter(x => ['动态', '语音通话', '设置', '打开调试界面', '登出'].includes(x))).toEqual(
    ['动态', '语音通话', '设置', '打开调试界面', '登出']);
  expect(texts).not.toContain('缓存管理');
  await press('设置');
  const settings = tree.root.findByType(SettingsScreen);
  expect(settings.findAllByType(TouchableOpacity).map(n => n.props.accessibilityLabel)).toEqual(
    ['LLM模型设置', '显示设置', '偏好设置', '缓存管理', '聊天和记忆迁移', '用户协议']);
});

it.each([
  ['LLM模型设置', 'ModelSettingsScreen'], ['偏好设置', 'PreferencesScreen'],
  ['缓存管理', 'CacheScreen'], ['聊天和记忆迁移', 'DataTransferScreen'], ['用户协议', 'AgreementScreen'],
])('%s 返回后回到设置，再返回聊天', async (label, component) => {
  await press('设置');
  await press(label);
  expect(tree.root.findAllByType(SettingsScreen)).toHaveLength(0);
  await act(async () => { tree.root.findByType(component as any).props.onClose(); });
  expect(tree.root.findAllByType(SettingsScreen)).toHaveLength(1);
  await press('返回');
  expect(tree.root.findAllByType(SettingsScreen)).toHaveLength(0);
});

it('显示选项保存颜色模式，系统返回键逐级返回', async () => {
  await press('设置'); await press('显示设置'); await press('深色');
  expect(await AsyncStorage.getItem(COLOR_MODE_STORAGE_KEY)).toBe('dark');
  const selected = tree.root.findAllByType(TouchableOpacity).find(n => n.props.accessibilityLabel === '深色')!;
  expect(selected.props.accessibilityState.checked).toBe(true);
  const back = dispatchBack;
  await act(async () => { expect(back()).toBe(true); });
  expect(tree.root.findAllByType(SettingsScreen)).toHaveLength(1);
  await act(async () => { expect(back()).toBe(true); });
  expect(tree.root.findAllByType(SettingsScreen)).toHaveLength(0);
});


it('三个图片按钮在按住时背景变深，仍保留动态未读提示', async () => {
  const brightness = (hex: string) => {
    const channels = hex.slice(1).match(/../g)!.map(value => parseInt(value, 16));
    return channels[0] * 0.2126 + channels[1] * 0.7152 + channels[2] * 0.0722;
  };
  for (const label of ['动态', '给天依打电话', '设置']) {
    const button = tree.root.findAllByType(Pressable).find(node => node.props.accessibilityLabel === label)!;
    const normal = Object.assign({}, ...button.props.style({ pressed: false }));
    const pressed = Object.assign({}, ...button.props.style({ pressed: true }));
    expect(brightness(pressed.backgroundColor)).toBeLessThan(brightness(normal.backgroundColor));
  }
  const dynamics = tree.root.findAllByType(Pressable).find(node => node.props.accessibilityLabel === '动态')!;
  expect(dynamics.findAllByType(Text).map(node => node.props.children)).toContain('3');
});


it('系统返回先关闭菜单，聊天页面不再拦截返回', async () => {
  await press('打开菜单');
  await act(async () => { expect(dispatchBack()).toBe(true); });
  expect(dispatchBack()).toBe(false);
});

it('动态由子页面处理返回，退出后刷新未读数并交还聊天返回', async () => {
  await press('打开菜单');
  await press('动态');
  expect(dispatchBack()).toBe(false);
  await act(async () => tree.root.findByType('DynamicsScreen' as any).props.onClose());
  expect(tree.root.findAllByType('DynamicsScreen' as any)).toHaveLength(0);
  expect(refreshUnread).toHaveBeenCalledTimes(1);
  expect(dispatchBack()).toBe(false);
});

it.each([
  ['LLM模型设置', 'ModelSettingsScreen'], ['偏好设置', 'PreferencesScreen'], ['用户协议', 'AgreementScreen'],
])('%s 系统返回先回设置再回聊天且注销监听', async (label, component) => {
  await press('设置'); await press(label);
  await act(async () => { expect(dispatchBack()).toBe(true); });
  expect(tree.root.findAllByType(component as any)).toHaveLength(0);
  expect(tree.root.findAllByType(SettingsScreen)).toHaveLength(1);
  await act(async () => { expect(dispatchBack()).toBe(true); });
  expect(dispatchBack()).toBe(false);
});

it.each(['缓存管理', '聊天和记忆迁移'])('%s 打开时由子页面处理返回，关闭后恢复设置返回', async label => {
  await press('设置'); await press(label);
  expect(dispatchBack()).toBe(false);
  const component = label === '缓存管理' ? 'CacheScreen' : 'DataTransferScreen';
  await act(async () => tree.root.findByType(component as any).props.onClose());
  await act(async () => { expect(dispatchBack()).toBe(true); });
  expect(dispatchBack()).toBe(false);
});


it.each(['菜单', '设置'])('点击%s头像进入双方选择和编辑页，系统返回回到来源页面', async origin => {
  if (origin === '菜单') await press('打开菜单');
  else await press('设置');
  const identity = tree.root.findAllByType(UserIdentity).find(n => Boolean(n.props.stacked) === (origin === '菜单'))!;
  expect(identity.findByType(Image).props.source).toEqual({ uri: 'data:image/png;base64,user' });
  await act(async () => identity.findByType(Pressable).props.onPress());
  expect(tree.root.findAllByType(AvatarSettingsScreen)).toHaveLength(1);
  expect(tree.root.findAllByType(SettingsScreen)).toHaveLength(0);
  await press('更换天依头像');
  expect(labels()).toContain('天依头像');
  await act(async () => { expect(dispatchBack()).toBe(true); });
  expect(tree.root.findAllByType(AvatarSettingsScreen)).toHaveLength(1);
  expect(labels()).toContain('更换头像');
  await act(async () => { expect(dispatchBack()).toBe(true); });
  expect(tree.root.findAllByType(AvatarSettingsScreen)).toHaveLength(0);
  expect(tree.root.findAllByType(SettingsScreen)).toHaveLength(origin === '设置' ? 1 : 0);
  if (origin === '设置') await act(async () => { expect(dispatchBack()).toBe(true); });
  expect(dispatchBack()).toBe(false);
});
