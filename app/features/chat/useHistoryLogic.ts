import { activeCache } from '../cache/cache';
import { Alert } from 'react-native';
import { useCallback, useEffect, useRef, useState } from "react";
import { ChatMessage } from "../../types/chat";
import { server_config } from "../../config/index";
import { getCachedHistory as getHistory } from "./getHistory";
import { addDebugTrace } from "../../utils/debug_trace";

export function useHistoryLogic(addHistoryMessage: (messages: ChatMessage[]) => void, enabled = true) {
    const [history_start_index, setHistoryStartIndex] = useState(-1); 
    const [historyLoading, setHistoryLoading] = useState(false);
    // ref 守卫：state 更新是异步的，同一帧内多次 onEndReached 会穿透 historyLoading 检查，
    // 导致并发请求、消息重复追加。用 ref 同步拦截并发调用。
    const loadingRef = useRef(false);
    useEffect(() => enabled ? activeCache().subscribe((all) => { if(all) setHistoryStartIndex(-1); }) : undefined, [enabled]);

    const loadHistory = useCallback(async (
        username: string,
        token: string,
        count: number = server_config.LOAD_HISTORY_COUNT 
    ): Promise<void> => {
        // 如果正在加载或已经到头，则直接返回
        if (loadingRef.current || historyLoading || history_start_index === 0) {
            return;
        }

        loadingRef.current = true;
        setHistoryLoading(true); 
        try {
            // 获取历史记录数据
            const result = await getHistory(username, token, count, history_start_index); 
            result.valid?.();
            if(result.warning)Alert.alert("历史同步提示",result.warning);
            setHistoryStartIndex(result.startIndex); 

            if (result.messages.length > 0) {
                // 将新加载的历史消息添加到现有消息列表的末尾
                addHistoryMessage(result.messages);
            }
        } catch (error) {
            addDebugTrace('history', 'load error', { error: String(error) });
            Alert.alert('历史加载失败', String(error));
        } finally {
            loadingRef.current = false;
            setHistoryLoading(false); 
        }
    }, [historyLoading, history_start_index, addHistoryMessage]); // 核心依赖项

    return {
        history_start_index,
        historyLoading,
        loadHistory,
    }; //
}