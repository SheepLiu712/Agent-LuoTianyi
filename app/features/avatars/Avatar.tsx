import React from 'react';
import { Image } from 'react-native';
import type { AvatarImage, AvatarSide } from './avatar_sync';

export function Avatar({ side, image, size = 36 }: { side: AvatarSide; image: AvatarImage; size?: number }) {
  return <Image accessibilityLabel={side === 'user' ? '我的头像' : '天依头像'}
    source={image ? { uri: image } : side === 'user'
      ? require('../../assets/images/user_icon.png') : require('../../assets/images/icon.png')}
    style={{ width: size, height: size, borderRadius: size / 2 }} resizeMode="contain" />;
}
