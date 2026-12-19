import React from 'react';
import { ScrollView, StyleSheet, Text, TouchableOpacity, View } from 'react-native';
import { useSafeAreaInsets } from 'react-native-safe-area-context';
import { SettingsHeader } from '../../shared/ui/SettingsHeader';
import { UserIdentity } from '../../shared/ui/UserIdentity';
import { COLOR_MODE_LABELS, type AppTheme, type ColorMode } from '../../shared/ui/theme';

export type SettingsDestination = 'models' | 'display' | 'preferences' | 'cache' | 'transfer' | 'agreement';
const entries: { key: SettingsDestination; label: string }[] = [
  { key: 'models', label: 'LLM模型设置' }, { key: 'display', label: '显示设置' },
  { key: 'preferences', label: '偏好设置' }, { key: 'cache', label: '缓存管理' },
  { key: 'transfer', label: '聊天和记忆迁移' }, { key: 'agreement', label: '用户协议' },
];

export default function SettingsScreen({ username, theme, onBack, onOpen, transferEnabled, avatarUri, onEditAvatar }: {
  username: string; theme: AppTheme; onBack: () => void;
  onOpen: (destination: SettingsDestination) => void; transferEnabled: boolean;
  avatarUri?: string | null; onEditAvatar: () => void;
}) {
  const insets = useSafeAreaInsets();
  return <View style={[styles.screen, { backgroundColor: theme.root, paddingTop: insets.top }]} accessibilityViewIsModal>
    <SettingsHeader title="设置" theme={theme} onBack={onBack} />
    <ScrollView contentContainerStyle={[styles.content, { paddingBottom: insets.bottom + 24 }]}>
      <UserIdentity username={username} theme={theme} avatarUri={avatarUri} onAvatarPress={onEditAvatar} />
      <View style={[styles.list, { backgroundColor: theme.surfaceAlt }]}>
        {entries.map(({ key, label }, index) => {
          const disabled = key === 'transfer' && !transferEnabled;
          return <TouchableOpacity key={key} accessibilityRole="button" accessibilityLabel={label}
            accessibilityState={{ disabled }} disabled={disabled} onPress={() => onOpen(key)}
            style={[styles.row, { borderTopWidth: index ? StyleSheet.hairlineWidth : 0, borderTopColor: theme.border }]}>
            <Text style={[styles.label, { color: disabled ? theme.textMuted : theme.text }]}>{label}</Text>
            <Text style={[styles.chevron, { color: theme.textMuted }]} accessibilityElementsHidden>›</Text>
          </TouchableOpacity>;
        })}
      </View>
    </ScrollView>
  </View>;
}

export function DisplaySettingsScreen({ theme, colorMode, onChange, onBack }: {
  theme: AppTheme; colorMode: ColorMode; onChange: (mode: ColorMode) => void; onBack: () => void;
}) {
  const insets = useSafeAreaInsets();
  return <View style={[styles.screen, { backgroundColor: theme.root, paddingTop: insets.top }]} accessibilityViewIsModal>
    <SettingsHeader title="显示设置" theme={theme} onBack={onBack} />
    <ScrollView contentContainerStyle={[styles.content, { paddingBottom: insets.bottom + 24 }]}>
      <Text style={[styles.section, { color: theme.textMuted }]}>颜色模式</Text>
      {(Object.keys(COLOR_MODE_LABELS) as ColorMode[]).map(mode => <TouchableOpacity key={mode}
        accessibilityRole="radio" accessibilityLabel={COLOR_MODE_LABELS[mode]} accessibilityState={{ checked: colorMode === mode }}
        onPress={() => onChange(mode)} style={[styles.row, styles.option, { backgroundColor: colorMode === mode ? theme.accentSoft : theme.surfaceAlt }]}>
        <Text style={[styles.label, { color: theme.text }]}>{COLOR_MODE_LABELS[mode]}</Text>
        {colorMode === mode && <Text style={{ color: theme.accentText }}>✓</Text>}
      </TouchableOpacity>)}
    </ScrollView>
  </View>;
}

const styles = StyleSheet.create({
  screen: { ...StyleSheet.absoluteFillObject, zIndex: 115 },
  content: { paddingHorizontal: 20 },
  list: { borderRadius: 16, overflow: 'hidden' },
  row: { minHeight: 58, paddingHorizontal: 18, paddingVertical: 16, flexDirection: 'row', alignItems: 'center', gap: 12 },
  label: { flex: 1, fontSize: 16, textAlign: 'left' },
  chevron: { fontSize: 24 },
  section: { fontSize: 14, marginTop: 24, marginBottom: 12 },
  option: { borderRadius: 12, marginBottom: 10 },
});
