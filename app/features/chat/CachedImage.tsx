import { local_config } from "@/config";
import React, { useEffect, useState } from "react";
import {
  ActivityIndicator,
  Image,
  ImageStyle,
  StyleProp,
  View,
} from "react-native";
import type { AccountSession } from "../account/credentials";
import { activeCache } from "../cache/cache";
import { addDebugTrace } from "../../utils/debug_trace";
interface Props {
  session: AccountSession;
  message_id: string;
  localUri: string;
  style?: StyleProp<ImageStyle>;
  maxWidth?: number;
  maxHeight?: number;
}
const errorUri = Image.resolveAssetSource(local_config.ERROR_IMAGE).uri;
export function CachedImage({
  session,
  message_id,
  localUri,
  style,
  maxWidth = 200,
  maxHeight = 200,
}: Props) {
  const [uri, setUri] = useState<string | null>(null);
  const [size, setSize] = useState({ width: maxWidth, height: maxHeight });
  useEffect(() => {
    let mounted = true;
    let pinned: string | null = null;
    const cache = activeCache();
    const generation = cache.generation;
    const release = () => {
      if (pinned) {
        const path = pinned;
        pinned = null;
        void cache
          .release(path)
          .catch((error) =>
            addDebugTrace("cache", "image release failed", {
              error: String(error),
            }),
          );
      }
    };
    const load = async () => {
      if (cache.username !== session.username || cache.token !== session.token)
        throw new Error("登录范围已改变");
      // 本地待发送图片尚无正式 UUID；服务端历史永远不携带设备路径。
      const path = localUri || (await cache.media(message_id, "image"));
      if (!localUri) pinned = path;
      cache.check(generation);
      if (!mounted) {
        release();
        return;
      }
      setUri(path);
      Image.getSize(
        path,
        (width, height) => {
          if (!mounted) return;
          try {
            cache.check(generation);
          } catch {
            return;
          }
          const scale = Math.min(maxWidth / width, maxHeight / height, 1);
          setSize({ width: width * scale, height: height * scale });
          release();
        },
        () => release(),
      );
    };
    void load().catch((error) => {
      release();
      addDebugTrace("image", "load failed", { error: String(error) });
      if (mounted) setUri(errorUri);
    });
    return () => {
      mounted = false;
      release();
    };
  }, [session, message_id, localUri, maxWidth, maxHeight]);
  return uri ? (
    <Image source={{ uri }} style={[style, size]} resizeMode="contain" />
  ) : (
    <View style={[style, { width: maxWidth, height: maxHeight }]}>
      <ActivityIndicator />
    </View>
  );
}
