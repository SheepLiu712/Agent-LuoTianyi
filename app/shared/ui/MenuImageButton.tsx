import React from 'react';
import { Pressable, StyleSheet, Text, View } from 'react-native';
import Feather from '@expo/vector-icons/Feather';
import type { AppTheme } from './theme';

const BUTTON_HEIGHT = 42 * 1.8;
const ICON_SIZE = BUTTON_HEIGHT * 0.8;
const icons = { dynamics: 'aperture', call: 'phone', settings: 'settings' } as const;

export function MenuImageButton({ kind, label, theme, onPress, disabled = false, badge = 0, accessibilityLabel = label }: {
  kind: keyof typeof icons; label: string; theme: AppTheme; onPress: () => void;
  disabled?: boolean; badge?: number; accessibilityLabel?: string;
}) {
  return <Pressable accessibilityRole="button" accessibilityLabel={accessibilityLabel}
    accessibilityState={{ disabled }} disabled={disabled} onPress={onPress}
    style={({ pressed }) => [styles.button, {
      backgroundColor: theme.name === 'dark'
        ? pressed ? '#14232E' : '#243845'
        : pressed ? '#CEE4F1' : '#EFF7FC',
      opacity: disabled ? 0.5 : 1,
    }]}>
    <View style={styles.icon} pointerEvents="none" accessibilityElementsHidden importantForAccessibility="no-hide-descendants">
      <Feather name={icons[kind]} size={ICON_SIZE} color="#82CFF2" />
    </View>
    <Text numberOfLines={1} adjustsFontSizeToFit minimumFontScale={0.75} style={[styles.label, { color: theme.text }]}>{label}</Text>
    {badge > 0 && <View style={[styles.badge, { backgroundColor: theme.accent }]}>
      <Text style={[styles.badgeText, { color: theme.name === 'dark' ? '#0F1419' : '#ffffff' }]}>
        {badge > 99 ? '99+' : String(badge)}
      </Text>
    </View>}
  </Pressable>;
}

const styles = StyleSheet.create({
  button: { width: '100%', height: BUTTON_HEIGHT, borderRadius: 8, marginBottom: 10, overflow: 'hidden', alignItems: 'center', justifyContent: 'center' },
  icon: { position: 'absolute', width: ICON_SIZE, height: ICON_SIZE, left: -ICON_SIZE * 0.2, bottom: -ICON_SIZE * 0.05, opacity: 0.75 },
  label: { width: '100%', fontSize: 24, lineHeight: 30, fontWeight: '900', textAlign: 'center', paddingHorizontal: 4 },
  badge: { position: 'absolute', top: 7, right: 7, minWidth: 20, height: 20, paddingHorizontal: 5, borderRadius: 10, alignItems: 'center', justifyContent: 'center' },
  badgeText: { fontSize: 11, fontWeight: '700' },
});
