import { CacheInvalidated, MobileCache, setActiveCache } from '../cache/cache';
import { server_config } from '../../config';
import * as FileSystem from 'expo-file-system/legacy';
import * as ImagePicker from 'expo-image-picker';
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { AppState } from 'react-native';
import { WebView } from 'react-native-webview';
import { setExpression } from '../../shared/character/live2d_helper';
import { MessageProcessor, type ChatFeedback } from './message_processor';
import { NetworkClient, type ConnectCallbacks } from './connection/network_client';
import { AgentMessagePayload, ChatMessage, createSystemChatMessage } from '../../types/chat';
import { addDebugTrace } from '../../utils/debug_trace';
import { useVoiceInput } from './useVoiceInput';
import { voicePlaybackManager } from './voice_playback_manager';
import { runImageSelection } from './image_selection';
import { mergeLoadedHistory } from './mergeHistory';
import { getCachedHistory } from './getHistory';
import type { ChatScrollIntent, ChatScrollIntentKind } from './chatScrollIntent';

interface ChatMessagesState {
  messages: ChatMessage[];
  scrollIntents: ChatScrollIntent[];
  seq: number;
}

function withScrollIntent(
  state: ChatMessagesState, messages: ChatMessage[], kind: ChatScrollIntentKind,
): ChatMessagesState {
  const seq = state.seq + 1;
  const intent: ChatScrollIntent = kind === 'follow-if-near-bottom' ? { kind, seq, addedCount: 1 } : { kind, seq };
  return { messages, seq, scrollIntents: [...state.scrollIntents, intent] };
}

function createUuid(prefix: string) {
  return `${prefix}-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;
}

export const useChatLogic = (
  webviewRef: React.RefObject<WebView | null>,
  username: string,
  messageToken: string,
  characterId: string,
) => {
  const [inputText, setInputText] = useState('');
  const [thinking, setThinking] = useState(false);
  const [messageState, setMessageState] = useState<ChatMessagesState>({
    messages: [], scrollIntents: [], seq: 0,
  });
  const { messages, scrollIntents } = messageState;
  const latestMessageState = useRef(messageState);
  const updateMessageState = useCallback((update: (current: ChatMessagesState) => ChatMessagesState) => {
    // 网络回调和用户事件按到达顺序提交，React 重放渲染时沿用同一个意图序号。
    const current = latestMessageState.current;
    const next = update(current);
    if (next === current) return;
    latestMessageState.current = next;
    setMessageState(next);
  }, []);
  const setMessages = useCallback((update: (previous: ChatMessage[]) => ChatMessage[]) => {
    updateMessageState((state) => ({ ...state, messages: update(state.messages) }));
  }, [updateMessageState]);
  const prependOutgoingMessage = useCallback((message: ChatMessage) => {
    updateMessageState((state) => withScrollIntent(state, [message, ...state.messages], 'force-bottom'));
  }, [updateMessageState]);
  const acknowledgeScrollIntents = useCallback((throughSeq: number) => {
    updateMessageState((state) => ({
      ...state, scrollIntents: state.scrollIntents.filter((intent) => intent.seq > throughSeq),
    }));
  }, [updateMessageState]);
  const cacheRef=useRef<MobileCache|null>(null);
  const [autoHistory,setAutoHistory] = useState(true);
  const [cacheReady,setCacheReady] = useState(false);
  const [historyRevision, setHistoryRevision] = useState(0);
  const [historyRecovery, setHistoryRecovery] = useState(0);
  const historyRevisionRef = useRef(0);
  const historySyncMode = useRef<'initial' | 'recent' | 'cleared'>('initial');
  const mergeRecentHistory = useRef<(items: ChatMessage[], beforeSync: Set<string>) => void>(() => undefined);

  const networkClientRef = useRef<NetworkClient | null>(null);
  const chatCallbacksRef = useRef<ConnectCallbacks | null>(null);
  const chatConnectionGenerationRef = useRef(0);
  const chatPausedForDataTransfer = useRef(false);
  const messageProcessorRef = useRef<MessageProcessor | null>(null);
  const recordingAudioRef = useRef(false);
  const playbackGeneration = useRef(0);
  const playbackTarget = useRef<string | null>(null);
  const clickTimestampsRef = useRef<number[]>([]);
  const voiceFilesRef = useRef(new Map<string, { localUri: string; durationMs: number }>());
  const voiceAckMapRef = useRef(new Map<string, string>());

  const updateMessageByUuid = useCallback((uuid: string, updater: (msg: ChatMessage) => ChatMessage) => {
    setMessages((prev) => prev.map((msg) => (msg.uuid === uuid ? updater(msg) : msg)));
  }, [setMessages]);

  const appendOrMergeAgentMessage = useCallback(
    (payload: AgentMessagePayload) => {
      if (payload.expression) setExpression(payload.expression, webviewRef);
      if (payload.display_in_chat === false) return;
      const convUuid = payload.uuid || createUuid('agent');
      const timestamp = Date.now();

      updateMessageState((state) => {
        const prev = state.messages;
        const index = prev.findIndex((msg) => msg.uuid === convUuid && !msg.isUser);
        // Some packets only carry state/expression updates; do not render empty bubbles.
        if (!payload.text && !payload.audio && index < 0) {
          return state;
        }

        if (index >= 0) {
          const target = prev[index];
          const merged: ChatMessage = {
            ...target,
            // 服务端约定文本只在每句话的首包携带（global_speaking_worker 首个分片带 text）。
            // 同 uuid 的重复文本包（at-least-once 重发）直接忽略，避免"同一句话显示两次"。
            content: payload.text && !target.content ? payload.text : target.content,
            audioAvailable: payload.audio ? true : target.audioAvailable,
            audioLocalUri: payload.audio || target.audioLocalUri,
          };
          const next = [...prev];
          next[index] = merged;
          return { ...state, messages: next };
        }

        const newMsg: ChatMessage = {
          uuid: convUuid,
          type: 'text',
          content: payload.text || '',
          isUser: false,
          timestamp,
          audioAvailable: !!payload.audio,
          audioLocalUri: payload.audio || undefined,
          audioPlayState: 'idle',
        };

        return withScrollIntent(state, [newMsg, ...prev], 'follow-if-near-bottom');
      });
    },
    [updateMessageState, webviewRef],
  );

  const appendSystemMessage = useCallback((text: string) => {
    if (!text) {
      return;
    }
    const message = createSystemChatMessage(text, createUuid('system'));
    updateMessageState((state) => withScrollIntent(state, [message, ...state.messages], 'follow-if-near-bottom'));
  }, [updateMessageState]);

  const stopUserVoicePlayback = useCallback(async () => {
    playbackGeneration.current += 1;
    playbackTarget.current = null;
    setMessages((prev) => prev.map((message) => ({ ...message, audioPlayState: 'idle',
      audioDownloadState: message.audioDownloadState === 'loading' ? undefined : message.audioDownloadState })));
    await voicePlaybackManager.stop();
  }, [setMessages]);

  const voiceInput = useVoiceInput({
    onRecordingStarted: (recordingId) => { void networkClientRef.current?.sendVoiceRecordingStarted(recordingId); },
    onRecordingCancelled: (recordingId) => { void networkClientRef.current?.sendVoiceRecordingCancelled(recordingId); },
    onRecordingCommitted: ({ uploadId, localUri, durationMs }) => {
      voiceFilesRef.current.set(uploadId, { localUri, durationMs });
      void voicePlaybackManager.cacheLocal(uploadId, localUri)
        .then((cachedUri) => updateMessageByUuid(uploadId, (msg) => ({ ...msg, audioLocalUri: cachedUri, audioAvailable: true })))
        .catch((error) => addDebugTrace('audio', 'cache recording failed', { error: String(error) }));
      prependOutgoingMessage({
        uuid: uploadId, type: 'audio', content: '[语音消息]', isUser: true, timestamp: Date.now(),
        durationMs, audioLocalUri: localUri, audioAvailable: true, sendStatus: 'waiting',
      });
      void messageProcessorRef.current?.sendVoice(uploadId, localUri, durationMs);
    },
    onStopAllAudio: async () => {
      recordingAudioRef.current = true;
      await Promise.all([messageProcessorRef.current?.setRecordingActive(true), stopUserVoicePlayback()]);
    },
    onRecordingEnded: () => {
      recordingAudioRef.current = false;
      void messageProcessorRef.current?.setRecordingActive(false);
    },
    onNotice: appendSystemMessage,
  });

  const onVoiceUploadStatus = voiceInput.onUploadStatus;

  useEffect(() => {
    if (!username || !messageToken) {
      return;
    }

    const cache = new MobileCache(server_config.BASE_URL,username,messageToken,characterId);
    setActiveCache(cache);cacheRef.current=cache;
    historySyncMode.current = 'initial';
    const networkClient = new NetworkClient();
    chatConnectionGenerationRef.current += 1;
    networkClientRef.current = networkClient;

    const feedback: ChatFeedback = {
      emitMessageIdentity: (localId,uuid) => setMessages(previous=>previous.filter(msg=>msg.uuid!==uuid||msg.uuid===localId)
        .map(msg=>msg.uuid===localId?{...msg,uuid}:msg)),
      emitAgentMessage: (payload) => {
        appendOrMergeAgentMessage(payload);
      },
      emitMessageStatus: (uuid, status) => {
        addDebugTrace('ui', 'message status update', { uuid, status });
        updateMessageByUuid(uuid, (msg) => ({ ...msg, sendStatus: status }));
        onVoiceUploadStatus(uuid, status);
      },
      emitAgentThinking: (isThinking) => {
        setThinking(isThinking);
      },
      emitLocalTtsState: (_event, convUuid) => {
        if (playbackTarget.current === convUuid) playbackTarget.current = null;
        updateMessageByUuid(convUuid, (msg) => ({ ...msg, audioPlayState: 'idle' }));
      },
      emitErrorText: (text) => {
        addDebugTrace('ui', 'error text', { text });
        appendSystemMessage(text);
      },
    };

    const processor = new MessageProcessor(
      networkClient,
      feedback,
      (base64Audio, isFinal, uuid) => {
        const view = webviewRef.current;
        if (!view) throw new Error('播放页面未就绪');
        const id = JSON.stringify(uuid);
        const jsCode = `if (window.feedAudioChunk) {
          window.feedAudioChunk(${JSON.stringify(base64Audio)}, ${isFinal}, ${id});
        } else {
          window.ReactNativeWebView.postMessage(JSON.stringify({type: 'audio_stopped', uuid: ${id}}));
        } true;`;
        view.injectJavaScript(jsCode);
      },
      () => {
        const jsCode = `window.stopServerAudio(); true;`;
        webviewRef.current?.injectJavaScript(jsCode);
      },
      (uploadId, messageUuid, durationMs) => {
        voiceAckMapRef.current.set(uploadId, messageUuid);
        void voicePlaybackManager.finalizeUpload(uploadId, messageUuid).then((uri) => {
          for (const uuid of [uploadId, messageUuid]) updateMessageByUuid(uuid, (msg) => ({
            ...msg, audioLocalUri: uri || undefined,
          }));
        }).catch((error) => addDebugTrace('audio', 'finalize recording cache failed', { error: String(error) }));
        updateMessageByUuid(uploadId, (msg) => ({
          ...msg,
          durationMs: durationMs ?? msg.durationMs,
          sendStatus: 'submitted',
        }));
      },
      stopUserVoicePlayback,
    );

    messageProcessorRef.current = processor;
    // 新版会话只使用作用域缓存，不能运行旧目录的扫描、淘汰及索引重写。
    // 在 onChatReady 中接入新版缓存；此处不初始化旧 voice_cache。

    let live = true;
    let readyReceived = false;
    let readySeen = false;
    let syncing: Promise<void> | null = null;
    let synchronizeAgain = false;
    const synchronizeHistory = (afterReady = false) => {
      if (!live || chatPausedForDataTransfer.current) return;
      if (syncing) {
        // 新连接就绪若晚于在途摘要，必须在就绪后再检查，不能沿用旧摘要。
        if (afterReady) synchronizeAgain = true;
        return;
      }
      syncing = (async () => {
        do {
          synchronizeAgain = false;
          const firstReady = !readySeen;
          const revision = historyRevisionRef.current;
          const beforeSync = new Set(latestMessageState.current.messages.map((message) => message.uuid));
          const mode = historySyncMode.current;
          if (firstReady || mode === 'cleared') {
            await cache.activate();
          } else if (mode === 'initial') {
            setHistoryRecovery((attempt) => attempt + 1);
          } else {
            const page = await getCachedHistory(username, messageToken, server_config.LOAD_HISTORY_COUNT, -1);
            page.valid?.();
            if (!live || revision !== historyRevisionRef.current || historySyncMode.current !== 'recent') return;
            mergeRecentHistory.current(page.messages, beforeSync);
            if (page.warning) feedback.emitErrorText(page.warning);
          }
          readySeen = true;
          if (live) setCacheReady(true);
        } while (live && synchronizeAgain);
      })().catch((error) => {
        if (live && !(error instanceof CacheInvalidated)) feedback.emitErrorText(String(error));
      }).finally(() => {
        syncing = null;
        if (live && synchronizeAgain) synchronizeHistory();
      });
    };
    const foreground = AppState?.addEventListener('change', (state) => {
      if (state === 'active' && readyReceived) synchronizeHistory();
    });
    const unsubscribeCache = cache.subscribe((all,reason)=>{ if(all){
      historySyncMode.current = reason === 'clear' ? 'cleared' : 'initial';
      setAutoHistory(reason!=="clear");
      historyRevisionRef.current++;setHistoryRevision(historyRevisionRef.current);
      updateMessageState((state) => ({
        ...state,
        messages: state.messages.filter((msg) => msg.sendStatus === 'waiting' || msg.sendStatus === 'failed'),
        scrollIntents: [],
      }));
    }});
    const callbacks: ConnectCallbacks = {
      onChatReady: () => { if(!live)return;readyReceived=true;processor.cache=cache;voicePlaybackManager.useCache(cache);synchronizeHistory(true); },
      onHistoryEvent: (type,payload) => { void cache.event(type,payload).catch(error=>feedback.emitErrorText(String(error))); },
      prepareOutgoing: (type,id,payload)=>cache.prepare(type,id,payload),
      confirmOutgoing: (id,payload)=>cache.confirm(id,payload),
      onAgentMessage: (payload, receipt) => {
        processor.onAgentMessage(payload, receipt);
      },
      onAgentStateChanged: (state) => {
        processor.onAgentStateChanged(state);
      },
      onError: (errorText) => {
        feedback.emitErrorText(errorText);
      },
      onLlmRequest: (payload, onDelta, signal) => processor.processLlmRequest(payload, onDelta, signal),
      getLlmMode: () => processor.getLlmMode(),
    };
    chatCallbacksRef.current = callbacks;
    if (!chatPausedForDataTransfer.current) {
      networkClient.connectWs(username, messageToken, characterId, callbacks);
    }

    return () => {
      live = false;
      foreground?.remove();
      chatConnectionGenerationRef.current += 1;
      processor.stop();
      void stopUserVoicePlayback();
      networkClient.disconnectWs();
      unsubscribeCache();setCacheReady(false);
      setActiveCache(null);
      chatCallbacksRef.current = null;
      messageProcessorRef.current = null;
      networkClientRef.current = null;
    };
  }, [appendOrMergeAgentMessage, appendSystemMessage, characterId, messageToken, onVoiceUploadStatus, setMessages, stopUserVoicePlayback, updateMessageByUuid, updateMessageState, username, webviewRef]);

  const canSend = useMemo(() => inputText.trim().length > 0, [inputText]);
  const canSendImage = true;

  const handleWebViewMessage = useCallback((event: any) => {
    try {
      const data = JSON.parse(event.nativeEvent.data);
      if (data.type === 'audio_finished' || data.type === 'audio_stopped') {
        if (typeof data.uuid === 'string') {
          messageProcessorRef.current?.onServerAudioFinished(data.uuid, data.type === 'audio_finished');
        }
        return;
      }
      if (data.type === 'touch') {
        // WebView 已经绘制触摸圆环；在线音频期间不再统计或发送触摸。
        if (chatPausedForDataTransfer.current || messageProcessorRef.current?.isServerAudioActive()) {
          return;
        }
        const now = Date.now();
        const timestamps = clickTimestampsRef.current;
        timestamps.push(now);
        // Keep only last 30s of clicks
        const cutoff = now - 30000;
        while (timestamps.length > 0 && timestamps[0] < cutoff) {
          timestamps.shift();
        }
        const count10s = timestamps.filter((t) => t > now - 10000).length;
        const count30s = timestamps.length;
        clickTimestampsRef.current = timestamps;
        // 新格式：touchArea 是字符串数组，附加 timeSinceLastSentTouch 和 touchCount
        const touchArea = data.touchArea || ['头'];
        void messageProcessorRef.current?.sendTouch(
          touchArea,
          { count_10s: count10s, count_30s: count30s },
          {
            timeSinceLastSentTouch: data.timeSinceLastSentTouch || 0,
            touchCount: data.touchCount || 1,
          },
        );
        return;
      }
    } catch {
      // ignore malformed WebView messages
    }
  }, []);

  const handleInputChange = useCallback((text: string) => {
    if (chatPausedForDataTransfer.current) return;
    setInputText(text);
    const trimmedLength = text.trim().length;
    // 清空输入时也发送 text_length=0 事件，通知服务端"用户已清空输入"并立即提取，而非继续等待补全
    void messageProcessorRef.current?.sendTypingEvent(trimmedLength);
  }, []);

  const handleSendText = useCallback(async () => {
    if (chatPausedForDataTransfer.current || !canSend) {
      return;
    }

    const uuid = createUuid('user');
    const text = inputText;
    setInputText('');
    addDebugTrace('ui', 'send text tapped', { uuid, textLength: text.length });

    prependOutgoingMessage({
      uuid, type: 'text', content: text, isUser: true, timestamp: Date.now(), sendStatus: 'waiting',
    });

    await messageProcessorRef.current?.sendText(uuid, text);
  }, [canSend, inputText, prependOutgoingMessage]);

  const handleSendImage = useCallback(async () => {
    if (chatPausedForDataTransfer.current) return;
    await runImageSelection({
      sendSelecting: async () => {
        await messageProcessorRef.current?.sendImageSelecting();
      },
      cancelSelecting: async () => {
        await messageProcessorRef.current?.sendImageSelectingCancel();
      },
      launchPicker: (legacy = false) =>
        ImagePicker.launchImageLibraryAsync({
          mediaTypes: ['images'],
          allowsEditing: false,
          quality: 1,
          legacy,
        }),
      emitError: (message) => appendSystemMessage(message),
      onSelected: async (asset) => {
        if (chatPausedForDataTransfer.current) return;
        const imageUri = asset.uri;
        const mimeType = asset.mimeType || 'image/jpeg';
        const uuid = createUuid('user-img');
        addDebugTrace('ui', 'send image selected', { uuid, imageUri, mimeType });

        prependOutgoingMessage({
          uuid, type: 'image', content: imageUri, isUser: true, timestamp: Date.now(), sendStatus: 'waiting',
        });

        await messageProcessorRef.current?.sendImage(uuid, imageUri, mimeType);
      },
    });
  }, [appendSystemMessage, prependOutgoingMessage]);

  // Both history controls share one toggle/preemption gate. The existing players
  // retain their own storage and native-load cancellation responsibilities.
  const toggleHistoryAudio = useCallback(async (uuid: string) => {
    if (chatPausedForDataTransfer.current || recordingAudioRef.current || messageProcessorRef.current?.isServerAudioActive()) return;
    const target = messages.find((msg) => msg.uuid === uuid);
    if (!target || target.audioAvailable === false || (target.isUser && target.sendStatus === 'waiting')) return;
    const generation = ++playbackGeneration.current;
    const stopping = playbackTarget.current === uuid;
    playbackTarget.current = stopping ? null : uuid;
    setMessages((prev) => prev.map((msg) => ({ ...msg, audioPlayState: 'idle',
      audioDownloadState: msg.audioDownloadState === 'loading' ? 'idle' : msg.audioDownloadState })));
    await Promise.all([voicePlaybackManager.stop(), messageProcessorRef.current?.stopLocalTts()]);
    const valid = () => generation === playbackGeneration.current && !recordingAudioRef.current
      && !messageProcessorRef.current?.isServerAudioActive();
    if (stopping || !valid()) return;
    // Stopped-player callbacks may have cleared its old identity.
    playbackTarget.current = uuid;
    try {
      if (target.isUser) {
        updateMessageByUuid(uuid, (msg) => ({ ...msg, audioDownloadState: 'loading' }));
        const playbackUuid = voiceAckMapRef.current.get(uuid) || uuid;
        if (target.audioLocalUri && (await FileSystem.getInfoAsync(target.audioLocalUri)).exists) {
          await voicePlaybackManager.cacheLocal(playbackUuid, target.audioLocalUri);
        }
        if (!valid()) return;
        await voicePlaybackManager.play(playbackUuid, messageToken, (state) => {
          if (!valid()) return;
          updateMessageByUuid(uuid, (msg) => ({ ...msg,
            audioDownloadState: state === 'loading' ? 'loading' : state === 'failed' ? 'failed' : 'ready',
            audioPlayState: state === 'playing' ? 'playing' : 'idle' }));
          if (state !== 'playing' && state !== 'loading') {
            playbackTarget.current = null;
          }
        });
      } else {
        if (target.audioLocalUri) messageProcessorRef.current?.setLocalAudioPath(uuid, target.audioLocalUri);
        const ok = await messageProcessorRef.current?.playLocalTtsByUuid(uuid);
        if (!valid()) return;
        if (ok) {
          updateMessageByUuid(uuid, (msg) => ({ ...msg, audioPlayState: 'playing' }));
        } else playbackTarget.current = null;
      }
    } catch {
      if (!valid()) return;
      playbackTarget.current = null;
      updateMessageByUuid(uuid, (msg) => ({ ...msg, audioDownloadState: 'failed', audioPlayState: 'idle' }));
      appendSystemMessage('语音加载失败，请稍后重试');
    }
  }, [appendSystemMessage, messageToken, messages, setMessages, updateMessageByUuid]);

  const handleToggleAgentAudio = toggleHistoryAudio;
  const toggleVoicePlayback = toggleHistoryAudio;

  const addLocalCallRecord = useCallback((record: ChatMessage) => {
    updateMessageState((state) => state.messages.some((message) => message.uuid === record.uuid
      || (message.type === 'call' && record.callId && message.callId === record.callId))
      ? state : withScrollIntent(state, [record, ...state.messages], 'force-bottom'));
  }, [updateMessageState]);

  const mergeHistory = useCallback((newMessages: ChatMessage[], beforeSync?: Set<string>) => {
    // 旧分页请求可能在迁移后返回，丢弃它，避免把已替换的记录加回列表。
    if (historyRevision !== historyRevisionRef.current) return;
    if (newMessages.length === 0) return;
    for (const msg of newMessages) {
      if (!msg.isUser && msg.audioAvailable && msg.audioLocalUri) {
        messageProcessorRef.current?.setLocalAudioPath(msg.uuid, msg.audioLocalUri);
      }
    }

    const serverUuids = new Set(newMessages.map((msg) => msg.uuid));
    const optimisticToReplace = new Set(
      [...voiceAckMapRef.current.entries()]
        .filter(([, messageUuid]) => serverUuids.has(messageUuid))
        .map(([uploadId]) => uploadId),
    );
    const normalized = newMessages.map((msg): ChatMessage => ({
      ...msg,
      sendStatus: msg.isUser ? 'submitted' : msg.sendStatus,
      audioPlayState: msg.audioPlayState || 'idle',
      audioDownloadState: msg.type === 'audio' ? 'idle' : msg.audioDownloadState,
    })).reverse();
    updateMessageState((state) => {
      const prev = state.messages;
      const retained = prev.filter((msg) => !optimisticToReplace.has(msg.uuid));
      const next = mergeLoadedHistory(retained, normalized);
      if (beforeSync) {
        // 最近页中的新记录放到下一条已知记录之前；保留同步期间新到的实时消息。
        const known = new Set(retained.map((message) => message.uuid));
        // 没有重叠时，新页在原历史之前，但不能越过同步期间新到的实时消息。
        let firstHistory = retained.findIndex((message) => beforeSync.has(message.uuid));
        if (firstHistory < 0) firstHistory = retained.length;
        for (let i = normalized.length - 1; i >= 0; i--) {
          if (known.has(normalized[i].uuid)) continue;
          const position = next.findIndex((message) => message.uuid === normalized[i].uuid);
          const [message] = next.splice(position, 1);
          const following = next.findIndex((item) => item.uuid === normalized[i + 1]?.uuid);
          next.splice(following < 0 ? firstHistory : following, 0, message);
        }
        // 重叠页没有改变列表，保留用户已经取得的分页资格。
        if (next.length === prev.length && next.every((message, index) => message === prev[index])) return state;
      }
      const kind = !beforeSync && prev.length === 0 && next.length > 0 ? 'initial-bottom' : 'preserve';
      return withScrollIntent(state, next, kind);
    });
  }, [historyRevision, updateMessageState]);
  const addHistoryMessage = useCallback((newMessages: ChatMessage[], { confirmed = true } = {}) => {
    if (historyRevision !== historyRevisionRef.current) return;
    if (confirmed) {
      historySyncMode.current = 'recent';
      setAutoHistory(true);
    }
    mergeHistory(newMessages);
  }, [historyRevision, mergeHistory]);
  useLayoutEffect(() => { mergeRecentHistory.current = mergeHistory; }, [mergeHistory]);

  const retryVoice = async (uuid: string) => {
    if (chatPausedForDataTransfer.current) return;
    const target = messages.find((message) => message.uuid === uuid);
    if (!target?.isUser || target.type !== 'audio' || target.sendStatus !== 'failed') return;
    if (!voiceInput.beginRetryUpload(uuid)) return;
    updateMessageByUuid(uuid, (message) => ({ ...message, sendStatus: 'waiting' }));
    try {
      const processor = messageProcessorRef.current;
      const file = voiceFilesRef.current.get(uuid);
      if (!file || !(await FileSystem.getInfoAsync(file.localUri)).exists) throw new Error('本地语音文件已不存在，无法重试');
      if (!processor) throw new Error('发送服务不可用，请稍后重试');
      await processor.sendVoice(uuid, file.localUri, file.durationMs);
      // 入队并非发送完成；由发送队列的终态通知解除重试锁定。
    } catch (error) {
      updateMessageByUuid(uuid, (message) => ({ ...message, sendStatus: 'failed' }));
      voiceInput.onUploadStatus(uuid, 'failed');
      appendSystemMessage(error instanceof Error ? error.message : '语音重试失败，请稍后重试');
    }
  };

  const pauseChatForDataTransfer = useCallback(() => {
    if (chatPausedForDataTransfer.current || recordingAudioRef.current || messageProcessorRef.current?.queueLength()) {
      return false;
    }
    chatPausedForDataTransfer.current = true;
    chatConnectionGenerationRef.current += 1;
    networkClientRef.current?.disconnectWs();
    setThinking(false);
    webviewRef.current?.injectJavaScript('window.stopServerAudio(); true;');
    messageProcessorRef.current?.onServerAudioFinished(undefined, false);
    void messageProcessorRef.current?.stopLocalTts().catch(() => undefined);
    void stopUserVoicePlayback().catch(() => undefined);
    return true;
  }, [stopUserVoicePlayback, webviewRef]);

  const resumeChat = useCallback(async () => {
    const client = networkClientRef.current;
    const callbacks = chatCallbacksRef.current;
    if (chatPausedForDataTransfer.current || !client || !callbacks || !username || !messageToken) return false;
    const generation = ++chatConnectionGenerationRef.current;
    const ready = await client.reconnectWs(username, messageToken, characterId, callbacks);
    return ready && generation === chatConnectionGenerationRef.current && client === networkClientRef.current;
  }, [characterId, messageToken, username]);

  const resumeChatAfterDataTransfer = useCallback((refreshHistory: boolean) => {
    if (refreshHistory) {
      // 迁移后的首屏由分页入口重新装载，重连不能先用最近页填充空列表。
      historySyncMode.current = 'initial';
      setAutoHistory(true);
      historyRevisionRef.current += 1;
      setHistoryRevision(historyRevisionRef.current);
      voiceAckMapRef.current.clear();
      voiceFilesRef.current.clear();
      updateMessageState((state) => ({ ...state, messages: [], scrollIntents: [] }));
    }
    chatPausedForDataTransfer.current = false;
    return resumeChat();
  }, [resumeChat, updateMessageState]);

  return {
    inputText,
    messages,
    retryCache: async()=>{
      try{await cacheRef.current?.activate();setCacheReady(true);return true;}
      catch(error){appendSystemMessage(String(error));return false;}
    },
    autoHistory,
    cacheReady,
    historyRevision,
    historyRecovery,
    scrollIntents,
    acknowledgeScrollIntents,
    canSend,
    canSendImage,
    thinking,
    setInputText: handleInputChange,
    addHistoryMessage,
    addLocalCallRecord,
    handleSendText,
    handleSendImage,
    handleWebViewMessage,
    handleToggleAgentAudio,
    toggleVoicePlayback,
    retryVoice,
    voiceInput,
    callSwitch: {
      prepare: async (clientRequestId: string, characterId: string) => {
        if (chatPausedForDataTransfer.current) throw new Error('CHAT_PAUSED_FOR_DATA_TRANSFER');
        const client = networkClientRef.current;
        if (!client) throw new Error('CHAT_TRANSPORT_UNAVAILABLE');
        await client.prepareCallSwitch(clientRequestId, characterId);
      },
    },
    resumeChat,
    pauseChatForDataTransfer,
    resumeChatAfterDataTransfer,
  };
};
