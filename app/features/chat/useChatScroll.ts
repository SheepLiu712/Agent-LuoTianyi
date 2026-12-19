import { useCallback, useLayoutEffect, useRef, useState } from 'react';
import { FlatList, type NativeScrollEvent, type NativeSyntheticEvent } from 'react-native';
import type { ChatMessage } from '../../types/chat';
import type { ChatScrollIntent } from './chatScrollIntent';

const NEAR_BOTTOM_THRESHOLD = 48;
const KEEP_VISIBLE = { minIndexForVisible: 0 };

interface BottomRequest {
  key: number;
  throughSeq: number;
  animated: boolean;
  newCount: number;
}

export function useChatScroll(
  intents: readonly ChatScrollIntent[], acknowledge: (throughSeq: number) => void, loadOlder: () => void,
) {
  const flatListRef = useRef<FlatList<ChatMessage>>(null);
  const [isNearBottom, setNearBottom] = useState(true);
  const lastScroll = useRef({ y: 0, height: 0 });
  const [unreadNewCount, setUnreadNewCount] = useState(0);
  const [manualReturn, setManualReturn] = useState(false);
  const [returning, setReturning] = useState(false);
  const [watchingOlderEdge, setWatchingOlderEdge] = useState(false);
  const watchingOlderEdgeRef = useRef(false);
  const watchOlderEdge = useCallback((watching: boolean) => {
    watchingOlderEdgeRef.current = watching;
    setWatchingOlderEdge(watching);
  }, []);
  const gesture = useRef({ started: false, moving: false, canPage: false, reachedEdge: false });
  const consumedSeq = useRef(0);
  const seenSeq = useRef(0);
  const committedRequest = useRef<BottomRequest | null>(null);
  const scheduledKey = useRef<number | null>(null);

  const throughSeq = intents.at(-1)?.seq ?? 0;
  const mustReturn = intents.some(({ kind }) => kind === 'initial-bottom' || kind === 'force-bottom');
  const newCount = intents.reduce((count, intent) => count + (intent.addedCount ?? 0), 0);
  const needsLayout = mustReturn || manualReturn || (newCount > 0 && isNearBottom && !returning);
  const [round, setRound] = useState({ key: 0, active: false });
  if (round.active !== needsLayout) {
    setRound({ key: round.key + Number(needsLayout), active: needsLayout });
  }
  const layoutKey = round.active ? round.key : null;
  const programmatic = needsLayout || returning;

  useLayoutEffect(() => {
    committedRequest.current = layoutKey === null
      ? null : { key: layoutKey, throughSeq, animated: manualReturn && !mustReturn, newCount };
    // 布局变更后只有新的、朝历史端的用户滚动才能再次触发分页。
    if (programmatic || throughSeq > seenSeq.current) {
      seenSeq.current = Math.max(seenSeq.current, throughSeq);
      gesture.current.canPage = false;
      gesture.current.reachedEdge = false;
      watchOlderEdge(false);
    }
    if (layoutKey !== null || throughSeq <= consumedSeq.current) return;
    consumedSeq.current = throughSeq;
    if (!isNearBottom && newCount > 0) setUnreadNewCount((count) => count + newCount);
    acknowledge(throughSeq);
  }, [acknowledge, isNearBottom, layoutKey, manualReturn, mustReturn, newCount, programmatic, throughSeq, watchOlderEdge]);

  const onBottomLayout = () => {
    if (layoutKey === null || committedRequest.current?.key !== layoutKey || scheduledKey.current === layoutKey) return;
    scheduledKey.current = layoutKey;
    // Fabric 先发布局事件、再挂载原生视图。下一帧使用本轮最新的请求。
    requestAnimationFrame(() => {
      const list = flatListRef.current;
      const request = committedRequest.current;
      if (!list || request?.key !== layoutKey) return;
      committedRequest.current = null;
      setRound({ key: layoutKey, active: false });
      const awayFromBottom = lastScroll.current.y > NEAR_BOTTOM_THRESHOLD;
      setReturning(awayFromBottom);
      gesture.current = { started: false, moving: false, canPage: false, reachedEdge: false };
      list.scrollToOffset({ offset: 0, animated: request.animated });
      setManualReturn(false);
      if (!request.animated || !awayFromBottom) {
        setUnreadNewCount(0);
      } else if (request.newCount > 0) {
        setUnreadNewCount((count) => count + request.newCount);
      }
      if (request.throughSeq > consumedSeq.current) {
        consumedSeq.current = request.throughSeq;
        acknowledge(request.throughSeq);
      }
    });
  };

  const loadOlderIfReady = () => {
    if (!gesture.current.canPage || !gesture.current.reachedEdge) return;
    gesture.current.canPage = false;
    gesture.current.reachedEdge = false;
    watchOlderEdge(false);
    loadOlder();
  };

  const onScroll = (event: NativeSyntheticEvent<NativeScrollEvent>) => {
    const { contentOffset: { y }, contentSize: { height } } = event.nativeEvent;
    const previous = lastScroll.current;
    lastScroll.current = { y, height };
    const nearBottom = y <= NEAR_BOTTOM_THRESHOLD;
    setNearBottom(nearBottom);
    if (nearBottom) {
      setReturning(false);
      setUnreadNewCount(0);
    }
    if (y <= 0 || y < previous.y) {
      gesture.current.canPage = false;
      if (y < previous.y) gesture.current.reachedEdge = false;
      if (!gesture.current.moving) watchOlderEdge(false);
    }
    if (!programmatic && gesture.current.moving && y > 0 && y > previous.y
      && (previous.height === 0 || height === previous.height)) {
      // 原生锚定可随内容增高移动偏移量。该事件本身不能取得分页资格。
      gesture.current.canPage = true;
      watchOlderEdge(true);
      loadOlderIfReady();
    }
  };

  return {
    flatListRef,
    maintainVisibleContentPosition: isNearBottom || programmatic ? undefined : KEEP_VISIBLE,
    layoutKey,
    onBottomLayout,
    onScroll,
    onScrollBeginDrag: () => {
      gesture.current = { started: true, moving: true, canPage: false, reachedEdge: false };
      setReturning(false);
      setManualReturn(false);
      watchOlderEdge(true);
    },
    onScrollEndDrag: () => {
      gesture.current.moving = false;
      watchOlderEdge(gesture.current.canPage);
    },
    onMomentumScrollBegin: () => {
      gesture.current.moving = gesture.current.started;
      if (gesture.current.moving) watchOlderEdge(true);
    },
    onMomentumScrollEnd: () => {
      gesture.current.started = false;
      gesture.current.moving = false;
      watchOlderEdge(gesture.current.canPage);
    },
    onEndReached: watchingOlderEdge && !programmatic ? () => {
      if (!watchingOlderEdgeRef.current || (!gesture.current.moving && !gesture.current.canPage)) return;
      // 边界回调可能早于滚动事件，也可能到松手后才派发。
      gesture.current.reachedEdge = true;
      loadOlderIfReady();
    } : undefined,
    unreadNewCount: isNearBottom || programmatic ? 0 : unreadNewCount,
    returnToBottom: () => setManualReturn(true),
  };
}
