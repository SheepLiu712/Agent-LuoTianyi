import * as FileSystem from 'expo-file-system/legacy';
import {server_config} from '../../config';
import {addDebugTrace} from '../../utils/debug_trace';
import { activeCache, CacheNetworkError } from '../cache/cache';
import { ChatMessage } from '../../types/chat';

export interface HistoryResponse {
    messages: ChatMessage[];
    startIndex: number;
    valid?: () => void;
    warning?: string;
}

export interface ImageResponse {
    success: boolean;
    error?: string;
    newClientPath?: string; // 确定的新的缓存路径，实际上是URI，包含了文件协议头
}

export function mapHistoryMessage(msg: any): ChatMessage {
    const isCall = msg.type === 'call' || msg.type === 'voice_call';
    const outcome = msg.outcome ?? msg.call_outcome;
    const callOutcome = outcome === 'connected' || outcome === 'cancelled_before_answer' || outcome === 'declined'
        ? outcome === 'cancelled_before_answer' ? 'cancelled' : outcome
        : undefined;
    // Persisted call times use the server's naive Beijing datetime format.
    const callTimestamp = isCall && typeof msg.timestamp === 'string'
        ? Date.parse(`${msg.timestamp.replace(' ', 'T')}+08:00`) : msg.timestamp;
    return {
        uuid: msg.uuid || "unknown_id",
        content: isCall ? '[语音通话]' : msg.content || (msg.type === 'audio' ? '[语音消息]' : ''),
        isUser: msg.source === 'user',
        type: isCall ? 'call' : msg.type,
        timestamp: isCall && !Number.isFinite(callTimestamp) ? undefined : callTimestamp,
        durationMs: isCall ? msg.active_duration_ms : msg.duration_ms ?? msg.durationMs,
        ...(isCall ? { callOutcome, callId: typeof msg.call_id === 'string' ? msg.call_id : undefined } : {}),
        audioAvailable: msg.type === 'audio' ? msg.audio_available !== false : undefined,
        audioPlayState: msg.type === 'audio' ? 'idle' : undefined,
    };
}

export async function getCachedHistory(
    username: string, token: string, count: number, end_index: number,
): Promise<HistoryResponse & { historyConfirmed: boolean }> {
    const cache = activeCache();
    if(cache.username !== username || cache.token !== token) throw new Error('登录范围已改变');
    const page = await cache.history(count, end_index);
    let warning = page.warning;
    let statuses: Awaited<ReturnType<typeof cache.statuses>> = [];
    if(!warning) {
        try { statuses = await cache.statuses(page.items); }
        catch(error) {
            if(!(error instanceof CacheNetworkError)) throw error;
            cache.check(page.generation);
            warning = '媒体状态查询失败，未缓存媒体的可用状态暂时未知';
            addDebugTrace('history', 'media status network failure', {error:String(error)});
        }
    }
    const messages = await Promise.all(page.items.map(async (row) => {
        const audio = statuses.find(item => item.message_uuid === row.uuid && item.purpose === 'user_audio');
        const local = row.type === 'audio' ? await cache.local(row.uuid, 'user_audio', false) : null;
        const message = mapHistoryMessage({...row, duration_ms: audio?.duration_ms
            ?? row.media.find(item => item.purpose === 'user_audio')?.duration_ms,
            audio_available: !!local || audio?.available === true});
        if(row.type === 'audio') message.audioAvailable = local ? true : audio?.available;
        if(local) message.audioLocalUri = local;
        if(!message.isUser) {
            const tts = await cache.local(row.uuid, 'assistant_tts', false);
            if(tts) Object.assign(message,{audioAvailable:true,audioLocalUri:tts,audioPlayState:'idle'});
        }
        return message;
    }));
    cache.check(page.generation);
    return { messages, startIndex: page.boundary, historyConfirmed: !page.warning, warning, valid: () => cache.check(page.generation) };
}
export async function getImage(username:string, token:string, message_id:string):Promise<ImageResponse> {
    const cache = activeCache();
    if(cache.username!==username||cache.token!==token)throw new Error('登录范围已改变');
    const path=await cache.media(message_id,'image');
    return {success:true,newClientPath:path};
}
export async function updateImagePath(_username:string,_token:string,_message_id:string,_newClientPath:string){return true;}

async function attachLocalAudioIfExists(msg: any, baseMessage: ChatMessage): Promise<ChatMessage> {
    // 历史音频使用固定本地缓存路径，重启后按 uuid 回连。
    // 唱歌消息在服务端以 type='sing' 持久化，同样需要回连音频（Bug#5）。
    if (baseMessage.isUser || !baseMessage.uuid || baseMessage.uuid === 'unknown_id') {
        return baseMessage;
    }
    if (baseMessage.type !== 'text' && baseMessage.type !== 'sing') {
        return baseMessage;
    }

    const localAudioUri = `${FileSystem.documentDirectory}tts_output/${baseMessage.uuid}.wav`;
    try {
        const info = await FileSystem.getInfoAsync(localAudioUri);
        if (info.exists) {
            return {
                ...baseMessage,
                audioAvailable: true,
                audioLocalUri: localAudioUri,
                audioPlayState: 'idle',
            };
        }
    } catch {
        // ignore relink errors and keep text message available
    }

    return baseMessage;
}

export async function getHistory(username: string, token: string, count: number, end_index: number): Promise<HistoryResponse> {
    try {
        const params = new URLSearchParams({
            username: username,
            count: count.toString(),
            end_index: end_index.toString()
        });
        const url = `${server_config.BASE_URL}/history?${params.toString()}`;
        const response = await fetch(url, {
            method: 'GET',
            headers: {
                'Content-Type': 'application/json',
                Authorization: `Bearer ${token}`,
            },
        });
        const data = await response.json();
        if (!response.ok) {
            addDebugTrace('history', 'fetch failed', { detail: data.detail || '未知错误' });
            return {
                messages: [],
                startIndex: 0,
            };
        }

        // 尝试把history中的消息转换为ChatMessage格式
        
        const messages: ChatMessage[] = await Promise.all(data.history.map(async (msg: any) => {
            const baseMessage = mapHistoryMessage(msg);

            return attachLocalAudioIfExists(msg, baseMessage);
        }));
        return {
            messages: messages,
            startIndex: data.start_index,
        };
        
    } catch (error) {
        addDebugTrace('history', 'getHistory error', { error: String(error) });
        return {
            messages: [],
            startIndex: 0,
        };
    }
}
