import { actionButtonStyles, actionButtonDisabled } from '../../shared/ui/actionButtonStyles';
import { useSafeAreaInsets } from 'react-native-safe-area-context';
import { SettingsHeader } from '../../shared/ui/SettingsHeader';
import { type AppTheme, THEMES } from '../../shared/ui/theme';
import React, { useEffect, useRef, useState } from "react";
import {
  Alert,
  Modal,
  Pressable,
  useWindowDimensions,
  ScrollView,
  Text,
  TouchableOpacity,
  View,
} from "react-native";
import { activeCache, ClearMode } from "./cache";
const choices = [
  ["older-6m", "超过6个月未使用"],
  ["older-3m", "超过3个月未使用"],
  ["older-1m", "超过1个月未使用"],
  ["media", "全部"],
] as const;
const mib = (bytes: number) => (bytes / 1024 ** 2).toFixed(2) + " MiB";
export default function CacheScreen({ onClose, theme = THEMES.light }: { onClose: () => void; theme?: AppTheme }) {
  const insets = useSafeAreaInsets();
  const primary = actionButtonStyles(theme);
  const [stats, setStats] = useState<Awaited<
    ReturnType<ReturnType<typeof activeCache>["stats"]>
  > | null>(null);
  const [mode, setMode] = useState<ClearMode>("older-6m");
  const { width, height } = useWindowDimensions();
  const limitAnchor = useRef<View>(null);
  const modeAnchor = useRef<View>(null);
  const [menu, setMenu] = useState<{
    kind: 'limit' | 'mode'; left: number; top: number; width: number;
  } | null>(null);
  const openMenu = (kind: 'limit' | 'mode') => {
    const anchor = kind === 'limit' ? limitAnchor : modeAnchor;
    anchor.current?.measureInWindow((x, y, w, h) => {
      const menuWidth = Math.min(Math.max(w, 184), width - 40);
      setMenu({ kind, left: Math.max(20, Math.min(x, width - menuWidth - 20)),
        top: Math.max(insets.top, Math.min(y + h + 4, height - insets.bottom - 208)), width: menuWidth });
    });
  };
  const goBack = () => {
    if (menu) setMenu(null);
    else if (!busy) onClose();
  };
  const [busy, setBusy] = useState(false);
  const report = (error: unknown) => Alert.alert("缓存操作失败", String(error));
  const refresh = () => activeCache().stats().then(setStats);
  useEffect(() => {
    void refresh().catch(report);
  }, []);
  const clear = async (mode: ClearMode) => {
    setBusy(true);
    try {
      const cache = activeCache();
      const preview = await cache.clear(mode);
      Alert.alert(
        "确认清理",
        `当前账号：${cache.username}\n当前服务器：${cache.server}\n预计清理 ${preview.count} 个媒体，释放 ${mib(preview.bytes)}。\n${mode === "all" ? "同时清除消息和同步记录。" : ""}\n不清理天依 TTS 缓存及必要索引，保留未决发送，不删除服务端内容。`,
        [
          { text: "取消", style: "cancel", onPress: () => setBusy(false) },
          {
            text: "清理",
            style: "destructive",
            onPress: () => {
              void cache
                .clear(mode, true)
                .then(async (result) => {
                  Alert.alert(
                    "清理完成",
                    `释放媒体 ${mib(result.bytes)}，跳过 ${result.skipped} 个使用中文件。\n不清理天依 TTS 缓存。`,
                  );
                  await refresh();
                })
                .catch(report)
                .finally(() => setBusy(false));
            },
          },
        ],
        { cancelable: false },
      );
    } catch (error) {
      report(error);
      setBusy(false);
    }
  };
  const button = (label: string, press: () => void) => (
    <TouchableOpacity
      disabled={busy}
      onPress={press}
      accessibilityRole="button"
      accessibilityLabel={label}
      accessibilityState={{ disabled: busy }}
      activeOpacity={0.8}
      style={[primary.container, { marginVertical: 6 }, busy && actionButtonDisabled]}
    >
      <Text style={primary.text}>{label}</Text>
    </TouchableOpacity>
  );
  return (
    <Modal
      onRequestClose={goBack}
    >
      <View style={{ flex: 1, paddingTop: insets.top, backgroundColor: theme.root }}>
      <View style={{ flex: 1 }} accessibilityElementsHidden={menu !== null}
        importantForAccessibility={menu ? 'no-hide-descendants' : 'auto'}>
      <SettingsHeader title="缓存管理" theme={theme} onBack={goBack} disabled={busy} />
      <ScrollView contentContainerStyle={{ padding: 20, paddingBottom: insets.bottom + 24 }}>
        <Text style={{ marginVertical: 16, color: theme.textMuted }}>
          所有清理均不清理天依 TTS 缓存及必要索引。
        </Text>
        {stats && (
          <Text style={{ color: theme.text }}>
            消息：{stats.count} 条；数据库：{mib(stats.database)}
            {"\n"}图片：{mib(stats.sizes.image)}；用户语音：
            {mib(stats.sizes.user_audio)}
            {"\n"}受保护 TTS：{mib(stats.sizes.assistant_tts)}
            {"\n"}合计：{mib(stats.total)}
          </Text>
        )}
        <Text style={{ marginTop: 24, marginBottom: 8, color: theme.textMuted, fontSize: 13, fontWeight: '600' }}>自动清理阈值</Text>
        <View style={{ flexDirection: 'row', alignItems: 'center', gap: 8, flexWrap: 'wrap' }}>
          <Text style={{ color: theme.text }}>图片与用户语音上限：</Text>
          <View ref={limitAnchor} collapsable={false}>
            <TouchableOpacity accessibilityRole="button" accessibilityLabel="选择自动清理阈值"
              accessibilityState={{ expanded: menu?.kind === 'limit', disabled: busy }} disabled={busy}
              onPress={() => openMenu('limit')}
              style={{ padding: 12, backgroundColor: theme.accentSoft, borderRadius: 8 }}>
              <Text style={{ color: theme.text }}>{stats?.limit ?? 512} MiB ▾</Text>
            </TouchableOpacity>
          </View>
        </View>
        <Text style={{ marginTop: 24, marginBottom: 8, color: theme.textMuted, fontSize: 13, fontWeight: '600' }}>手动清理媒体</Text>
        <View style={{ flexDirection: 'row', alignItems: 'center', gap: 8 }}>
          <View ref={modeAnchor} collapsable={false} style={{ flex: 1 }}>
            <TouchableOpacity accessibilityRole="button" accessibilityLabel="选择媒体清理规则"
              accessibilityState={{ expanded: menu?.kind === 'mode', disabled: busy }} disabled={busy}
              onPress={() => openMenu('mode')}
              style={{ padding: 12, backgroundColor: theme.accentSoft, borderRadius: 8 }}>
              <Text style={{ color: theme.text }} numberOfLines={1} adjustsFontSizeToFit>
                {choices.find((choice) => choice[0] === mode)![1]} ▾
              </Text>
            </TouchableOpacity>
          </View>
          {button("清理", () => { void clear(mode); })}
        </View>
        {button("清理全部本地缓存", () => {
          void clear("all");
        })}
      </ScrollView>
      </View>
      {menu && (
        <View style={{ position: 'absolute', top: 0, bottom: 0, left: 0, right: 0 }}>
          <Pressable accessibilityRole="button" accessibilityLabel="收起下拉菜单"
            onPress={() => setMenu(null)} style={{ position: 'absolute', top: 0, bottom: 0, left: 0, right: 0 }} />
          <View style={{ position: 'absolute', left: menu.left, top: menu.top, width: menu.width,
            backgroundColor: theme.root, borderColor: theme.border, borderWidth: 1, borderRadius: 8,
            elevation: 8, overflow: 'hidden' }}>
            {(menu.kind === 'limit'
              ? [256, 512, 1024, 2048].map(value => ({ value, label: `${value} MiB` }))
              : choices.map(([value, label]) => ({ value, label }))).map(({ value, label }) => (
              <TouchableOpacity key={value} accessibilityRole="button" accessibilityLabel={label}
                accessibilityState={{ selected: value === (menu.kind === 'limit' ? stats?.limit ?? 512 : mode) }}
                style={{ paddingHorizontal: 14, height: 48, justifyContent: 'center',
                  backgroundColor: value === (menu.kind === 'limit' ? stats?.limit ?? 512 : mode) ? theme.accentSoft : theme.root }}
                onPress={() => {
                  setMenu(null);
                  if (typeof value === 'number') {
                    setBusy(true);
                    void activeCache().setLimit(value).then(refresh).catch(report).finally(() => setBusy(false));
                  } else setMode(value);
                }}>
                <Text style={{ color: theme.text }}>{label}</Text>
              </TouchableOpacity>
            ))}
          </View>
        </View>
      )}
      </View>
    </Modal>
  );
}
