import { useSafeAreaInsets } from 'react-native-safe-area-context';
import { SettingsHeader } from '../../shared/ui/SettingsHeader';
import { type AppTheme, THEMES } from '../../shared/ui/theme';
import React, { useEffect, useState } from "react";
import {
  Alert,
  Modal,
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
  const [stats, setStats] = useState<Awaited<
    ReturnType<ReturnType<typeof activeCache>["stats"]>
  > | null>(null);
  const [mode, setMode] = useState<ClearMode>("older-6m");
  const [select, setSelect] = useState(false);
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
      style={{
        padding: 14,
        marginVertical: 6,
        backgroundColor: theme.accentSoft,
        borderRadius: 8,
      }}
    >
      <Text style={{ color: theme.text }}>{label}</Text>
    </TouchableOpacity>
  );
  return (
    <Modal
      onRequestClose={() => {
        if (!busy) onClose();
      }}
    >
      <View style={{ flex: 1, paddingTop: insets.top, backgroundColor: theme.root }}>
      <SettingsHeader title="缓存管理" theme={theme} onBack={onClose} disabled={busy} />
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
        {button(`图片与用户语音上限：${stats?.limit ?? 512} MiB`, () =>
          Alert.alert("缓存上限", "TTS 不计入该上限", [
            ...[256, 512, 1024, 2048].map((limit) => ({
              text: `${limit} MiB`,
              onPress: () => {
                setBusy(true);
                void activeCache()
                  .setLimit(limit)
                  .then(refresh)
                  .catch(report)
                  .finally(() => setBusy(false));
              },
            })),
            { text: "取消", style: "cancel" },
          ]),
        )}
        <View style={{ flexDirection: "row", alignItems: "center", gap: 8 }}>
          <Text style={{ color: theme.text }}>清理</Text>
          {button(choices.find((choice) => choice[0] === mode)![1] + " ▾", () =>
            setSelect(!select),
          )}
          <Text style={{ color: theme.text }}>媒体</Text>
        </View>
        {select &&
          choices.map(([value, label]) => (
            <View key={value}>
              {button(label, () => {
                setMode(value);
                setSelect(false);
              })}
            </View>
          ))}
        {button("清理", () => {
          void clear(mode);
        })}
        {button("清理全部本地缓存", () => {
          void clear("all");
        })}
      </ScrollView>
      </View>
    </Modal>
  );
}
