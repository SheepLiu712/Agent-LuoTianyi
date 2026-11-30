import React from 'react';
import { Image, StyleSheet, Text, View } from 'react-native';
import type { AppTheme } from './theme';

export function UserIdentity({ username, theme, stacked = false }: {
  username: string; theme: AppTheme; stacked?: boolean;
}) {
  return <View style={[styles.identity, stacked && styles.stacked]}>
    <Image source={require('../../assets/images/user_icon.png')} accessibilityLabel="用户头像" style={styles.avatar} />
    <Text style={[styles.username, { color: theme.text }]}>{username}</Text>
  </View>;
}

const styles = StyleSheet.create({
  identity: { flexDirection: 'row', alignItems: 'center', gap: 14, paddingVertical: 20 },
  stacked: { flexDirection: 'column', alignItems: 'flex-start', gap: 12 },
  avatar: { width: 56, height: 56, borderRadius: 28 },
  username: { flexShrink: 1, fontSize: 20, fontWeight: '700', textAlign: 'left' },
});
