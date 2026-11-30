import React from 'react';
import { Pressable, StyleSheet, Text, View } from 'react-native';
import type { AppTheme } from './theme';

export function SettingsHeader({ title, theme, onBack, disabled = false, action }: {
  title: string; theme: AppTheme; onBack: () => void; disabled?: boolean; action?: React.ReactNode;
}) {
  return <View style={[styles.header, { backgroundColor: theme.surface, borderBottomColor: theme.border }]}>
    <Pressable accessibilityRole="button" accessibilityLabel="返回" accessibilityState={{ disabled }}
      disabled={disabled} onPress={onBack}
      style={({ pressed }) => [styles.back, { opacity: disabled ? 0.45 : pressed ? 0.7 : 1 }]}>
      <Text style={[styles.backText, theme.name === 'dark' && { color: theme.accentText }]}>返回</Text>
    </Pressable>
    <Text accessibilityRole="header" style={[styles.title, { color: theme.text }]}>{title}</Text>
    <View style={styles.action}>{action}</View>
  </View>;
}

const styles = StyleSheet.create({
  header: { flexDirection: 'row', alignItems: 'center', paddingHorizontal: 16, paddingVertical: 8, borderBottomWidth: 1, gap: 8 },
  back: { minWidth: 64, minHeight: 44, justifyContent: 'center' },
  backText: { color: '#66BDE8', fontSize: 16, fontWeight: '600' },
  title: { flex: 1, textAlign: 'center', fontSize: 17, fontWeight: '700' },
  action: { minWidth: 64, alignItems: 'flex-end' },
});
