import React from 'react';
import { Image, Pressable, StyleSheet, Text, View } from 'react-native';
import type { AppTheme } from './theme';

export function UserIdentity({ username, theme, stacked = false, avatarUri, onAvatarPress }: {
  username: string; theme: AppTheme; stacked?: boolean; avatarUri?: string | null; onAvatarPress?: () => void;
}) {
  return <View style={[styles.identity, stacked && styles.stacked]}>
    <Pressable accessibilityRole="button" accessibilityLabel="更换头像" disabled={!onAvatarPress}
      onPress={onAvatarPress} style={({ pressed }) => ({ opacity: pressed ? 0.7 : 1 })}>
      <Image source={avatarUri ? { uri: avatarUri } : require('../../assets/images/user_icon.png')}
        accessibilityLabel="用户头像" style={styles.avatar} />
    </Pressable>
    <Text style={[styles.username, { color: theme.text }]}>{username}</Text>
  </View>;
}

const styles = StyleSheet.create({
  identity: { flexDirection: 'row', alignItems: 'center', gap: 14, paddingVertical: 20 },
  stacked: { flexDirection: 'column', alignItems: 'flex-start', gap: 12 },
  avatar: { width: 56, height: 56, borderRadius: 28 },
  username: { flexShrink: 1, fontSize: 20, fontWeight: '700', textAlign: 'left' },
});
