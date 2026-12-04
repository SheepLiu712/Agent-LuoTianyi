import { activeCache } from '../cache/cache';
import { Alert } from 'react-native';
import { useCallback, useEffect, useRef, useState } from "react";
import { ChatMessage } from "../../types/chat";
import { server_config } from "../../config/index";
import { getCachedHistory as getHistory } from "./getHistory";
import { addDebugTrace } from "../../utils/debug_trace";

export function useHistoryLogic(
    addHistoryMessage: (messages: ChatMessage[], options: { confirmed: boolean }) => void, enabled = true,
) {
    const [history_start_index, setHistoryStartIndex] = useState(-1);
    const [historyLoading, setHistoryLoading] = useState(false);
    const [hasConfirmedPage, setHasConfirmedPage] = useState(false);
    const loadingRef = useRef(false);
    useEffect(() => enabled ? activeCache().subscribe((all) => {
        if (all) {
            setHistoryStartIndex(-1);
            setHasConfirmedPage(false);
        }
    }) : undefined, [enabled]);

    const loadHistory = useCallback((
        username: string,
        token: string,
        { fromLatest = false } = {},
    ): Promise<void> | false => {
        // 同步返回是否接纳请求，避免把忙碌期间的恢复事件标记为已处理。
        if (loadingRef.current || (!fromLatest && history_start_index === 0)) {
            return false;
        }

        loadingRef.current = true;
        setHistoryLoading(true);
        return (async () => {
            try {
                const result = await getHistory(
                    username, token, server_config.LOAD_HISTORY_COUNT, fromLatest ? -1 : history_start_index,
                );
                result.valid?.();
                if (result.warning) Alert.alert('历史同步提示', result.warning);
                if (result.historyConfirmed || result.messages.length > 0) setHistoryStartIndex(result.startIndex);
                addHistoryMessage(result.messages, { confirmed: result.historyConfirmed });
                if (result.historyConfirmed) setHasConfirmedPage(true);
            } catch (error) {
                addDebugTrace('history', 'load error', { error: String(error) });
                Alert.alert('历史加载失败', String(error));
            } finally {
                loadingRef.current = false;
                setHistoryLoading(false);
            }
        })();
    }, [history_start_index, addHistoryMessage]);

    return {
        history_start_index,
        historyLoading,
        hasConfirmedPage,
        loadHistory,
    }; //
}
