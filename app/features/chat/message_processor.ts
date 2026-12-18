import type { MobileCache } from '../cache/cache';
import { Buffer } from 'buffer';
import { Audio } from 'expo-av';
import * as FileSystem from 'expo-file-system/legacy';
import { AgentMessagePayload, type SendStatus } from '../../types/chat';
import { addDebugTrace } from '../../utils/debug_trace';
import { buildChatCompletionsPayload, callLlmProvider } from '../../shared/client-model/llm_client';
import { getLlmModulesConfig, getModuleConfig } from '../../shared/client-model/llm_key_storage';
import { validateClientModelRequirements, validateJsonResponse } from '../../shared/client-model/llm_requirements';
import { NetworkClient } from './connection/network_client';
import type { PlaybackReceipt } from './connection/ws_transport';

export interface ChatFeedback {
  emitAgentMessage(payload: AgentMessagePayload): void;
  emitMessageStatus(uuid: string, status: SendStatus): void;
  emitMessageIdentity?(localId:string,uuid:string):void;
  emitAgentThinking(thinking: boolean): void;
  emitLocalTtsState(event: 'finished' | 'stopped', uuid: string): void;
  emitErrorText(message: string): void;
}

type SendKind =
  | 'text'
  | 'proactive'
  | 'image'
  | 'typing'
  | 'touch'
  | 'image_selecting'
  | 'image_selecting_cancel'
  | 'voice';
  

type SendItem = { clientMsgId: string; retryAttempt: number; enqueuedAtMs: number } & (
  | { kind: 'text'; uuid: string; text: string }
  | { kind: 'proactive'; uuid: string; text: string }
  | { kind: 'image'; uuid: string; imageUri: string; mimeType: string }
  | { kind: 'typing'; textLength: number }
  | { kind: 'touch'; touchArea: string | string[]; clickFrequency?: Record<string, number>; touchMeta?: Record<string, unknown> }
  | { kind: 'image_selecting' }
  | { kind: 'image_selecting_cancel' }
  | { kind: 'voice'; uuid: string; localUri: string; durationMs: number }
);

export const VOICE_UPLOAD_BUDGET_MS = 15000;

export const MAX_DURABLE_RETRY_ATTEMPTS = 8;
export const MAX_DURABLE_MESSAGE_AGE_MS = 4 * 60 * 1000;

export function isDurableSendKind(kind: SendKind) {
  return kind === 'text' || kind === 'image' || kind === 'proactive' || kind === 'voice';
}

export function canRetryDurableMessage(
  retryAttempt: number,
  enqueuedAtMs: number,
  retryDelayMs: number,
  nowMs = Date.now(),
) {
  return (
    retryAttempt < MAX_DURABLE_RETRY_ATTEMPTS
    && nowMs - enqueuedAtMs + retryDelayMs < MAX_DURABLE_MESSAGE_AGE_MS
  );
}

interface SendResult {
  ok: boolean;
  error?: string;
  drop?: boolean;
  message_uuid?: string;
  duration_ms?: number;
}

function isTerminalSendError(errorText?: string) {
  const text = (errorText || '').toLowerCase();
  return text.includes('failed to read image file');
}

function getTerminalImageErrorText(errorText?: string) {
  const error = errorText?.trim();
  if (error?.toUpperCase().includes('MEDIA_TOO_LARGE') || error?.includes('图片过大')) {
    return '图片过大（上限约 6 MB），请选择更小的图片';
  }
  return `图片发送失败：${error || '未知错误'}`;
}

export function getSendRetryDelayMs(retryAttempt: number) {
  return Math.min(2 ** Math.max(0, retryAttempt), 30) * 1000;
}

function getErrorMessage(error: unknown) {
  if (error instanceof Error) {
    return error.message || String(error);
  }
  if (typeof error === 'string') {
    return error;
  }
  try {
    return JSON.stringify(error);
  } catch {
    return String(error);
  }
}

function normalizeBase64Chunk(input: string) {
  const idx = input.indexOf(',');
  const raw = idx >= 0 ? input.slice(idx + 1) : input;
  return raw.replace(/\s+/g, '').replace(/-/g, '+').replace(/_/g, '/');
}

function padBase64(input: string) {
  const mod = input.length % 4;
  if (mod === 0) {
    return input;
  }
  if (mod === 2) {
    return `${input}==`;
  }
  if (mod === 3) {
    return `${input}=`;
  }
  return input;
}

function isValidBase64(input: string) {
  return /^[A-Za-z0-9+/]*={0,2}$/.test(input);
}

function decodeChunkBase64(chunk: string, index: number) {
  const normalized = padBase64(normalizeBase64Chunk(chunk));
  if (!isValidBase64(normalized)) {
    throw new Error(`invalid base64 chars at chunk index ${index}`);
  }
  return Buffer.from(normalized, 'base64');
}

function mergeAudioChunksAsBase64(chunks: string[]) {
  const buffers = chunks.map((chunk, index) => decodeChunkBase64(chunk, index));
  return Buffer.concat(buffers).toString('base64');
}

export class MessageProcessor {
  cache:MobileCache|null=null;
  private readonly networkClient: NetworkClient;
  private readonly feedback: ChatFeedback;
  private readonly feedServerAudioChunk: (base64Audio: string, isFinal: boolean, uuid: string) => void;
  private readonly stopServerAudio: () => void;
  private readonly onVoiceFinalized?: (uploadId: string, messageUuid: string, durationMs?: number) => void;
  private sendQueue: SendItem[] = [];
  private sendLoopRunning = false;
  private stopRequested = false;
  private localSound: Audio.Sound | null = null;
  private localPlayingUuid: string | null = null;
  private localPlaybackRequestId = 0;
  private serverAudioPlaying = false;
  private playingUuid: string | null = null;
  private completedUuid: string | null = null;
  private recordingActive = false;
  private readonly openServerMessages = new Set<string>();
  private readonly mutedServerMessages = new Set<string>();
  private pendingServerAudioChunks = 0;
  private readonly audioChunksByUuid = new Map<string, string[]>();
  private readonly audioPathByUuid = new Map<string, string>();
  private readonly transientMessageUuids = new Set<string>();
  private lastTypingSentAt = 0;
  private readonly serverAudioFinishWaiters: (() => void)[] = [];
  private incomingMessageChain: Promise<void> = Promise.resolve();
  // 消息级幂等：uuid -> 已处理过的分片包签名集合（text+audio+expression+final），用于跳过服务端 at-least-once 重发的重复分片
  private readonly seenPacketsByUuid = new Map<string, Set<string>>();
  private static readonly MAX_TRACKED_MESSAGES = 50;

  constructor(
    networkClient: NetworkClient,
    feedback: ChatFeedback,
    feedServerAudioChunk: (base64Audio: string, isFinal: boolean, uuid: string) => void,
    stopServerAudio?: () => void,
    onVoiceFinalized?: (uploadId: string, messageUuid: string, durationMs?: number) => void,
    private readonly stopUserVoicePlayback: () => Promise<void> = async () => {},
  ) {
    this.networkClient = networkClient;
    this.feedback = feedback;
    this.feedServerAudioChunk = feedServerAudioChunk;
    this.stopServerAudio = stopServerAudio || (() => {});
    this.onVoiceFinalized = onVoiceFinalized;
  }

  stop() {
    this.stopRequested = true;
    this.sendQueue = [];
    this.stopServerAudio();
    this.onServerAudioFinished(undefined, false);
    void this.stopLocalTts();
  }

  queueLength() {
    return this.sendQueue.length;
  }

  setLocalAudioPath(convUuid: string, localUri: string) {
    this.audioPathByUuid.set(convUuid, localUri);
  }

  async sendText(uuid: string, text: string) {
    this.sendQueue.push({
      kind: 'text', uuid, text, clientMsgId: this.nextClientMsgId(), retryAttempt: 0, enqueuedAtMs: Date.now(),
    });
    addDebugTrace('send', 'enqueue text', { uuid, queueLength: this.sendQueue.length, textLength: text.length });
    this.feedback.emitMessageStatus(uuid, 'waiting');
    this.startSendLoop();
  }

  async sendProactiveText(uuid: string, text: string) {
    this.sendQueue.push({
      kind: 'proactive', uuid, text, clientMsgId: this.nextClientMsgId(), retryAttempt: 0, enqueuedAtMs: Date.now(),
    });
    addDebugTrace('send', 'enqueue proactive text', { uuid, queueLength: this.sendQueue.length, textLength: text.length });
    this.startSendLoop();
  }

  async sendImage(uuid: string, imageUri: string, mimeType: string) {
    this.sendQueue.push({
      kind: 'image', uuid, imageUri, mimeType, clientMsgId: this.nextClientMsgId(), retryAttempt: 0, enqueuedAtMs: Date.now(),
    });
    addDebugTrace('send', 'enqueue image', { uuid, queueLength: this.sendQueue.length, mimeType });
    this.feedback.emitMessageStatus(uuid, 'waiting');
    this.startSendLoop();
  }

  async sendVoice(uuid: string, localUri: string, durationMs: number) {
    const item: SendItem = { kind: 'voice', uuid, localUri, durationMs, clientMsgId: uuid, retryAttempt: 0, enqueuedAtMs: Date.now() };
    this.sendQueue.push(item); this.audioPathByUuid.set(uuid, localUri); this.feedback.emitMessageStatus(uuid, 'waiting'); this.startSendLoop();
  }

  async sendTouch(touchArea: string | string[], clickFrequency?: Record<string, number>, touchMeta?: Record<string, unknown>) {
    if (this.hasServerAudioPriority()) {
      addDebugTrace('send', 'touch suppressed by server audio', { touchArea });
      return;
    }
    addDebugTrace('send', 'enqueue touch', { touchArea, queueLength: this.sendQueue.length });
    this.sendQueue.push({
      kind: 'touch', touchArea, clickFrequency, touchMeta, clientMsgId: this.nextClientMsgId(), retryAttempt: 0,
      enqueuedAtMs: Date.now(),
    });
    this.startSendLoop();
  }

  async sendTypingEvent(textLength: number) {
    const now = Date.now();
    // 0 长度事件表示用户清空了输入，必须立即发送、不受节流限制（对齐桌面端实现）
    if (now - this.lastTypingSentAt < 400 && textLength > 0) {
      return;
    }
    if (this.sendQueue.length > 0) {
      return;
    }
    this.lastTypingSentAt = now;
    this.sendQueue.push({
      kind: 'typing', textLength, clientMsgId: this.nextClientMsgId(), retryAttempt: 0, enqueuedAtMs: Date.now(),
    });
    addDebugTrace('send', 'enqueue typing', { queueLength: this.sendQueue.length, textLength });
    this.startSendLoop();
  }

  async sendImageSelecting() {
    addDebugTrace('send', 'enqueue image_selecting');
    this.sendQueue.push({
      kind: 'image_selecting', clientMsgId: this.nextClientMsgId(), retryAttempt: 0, enqueuedAtMs: Date.now(),
    });
    this.startSendLoop();
  }

  async sendImageSelectingCancel() {
    addDebugTrace('send', 'enqueue image_selecting_cancel');
    this.sendQueue.push({
      kind: 'image_selecting_cancel', clientMsgId: this.nextClientMsgId(), retryAttempt: 0, enqueuedAtMs: Date.now(),
    });
    this.startSendLoop();
  }

  async playLocalTtsByUuid(convUuid: string) {
    if (this.recordingActive || this.hasServerAudioPriority()) {
      addDebugTrace('audio', 'play blocked by server audio playing', { convUuid });
      return false;
    }

    const requestId = ++this.localPlaybackRequestId;

    const localUri = this.audioPathByUuid.get(convUuid);
    if (!localUri) {
      addDebugTrace('audio', 'play blocked: no local path found', { convUuid });
      return false;
    }

    try {
      const info = await FileSystem.getInfoAsync(localUri);
      if (!info.exists) {
        addDebugTrace('audio', 'play blocked: local file missing', { convUuid, localUri });
        return false;
      }
    } catch (error) {
      addDebugTrace('audio', 'play blocked: file stat failed', {
        convUuid,
        localUri,
        error: getErrorMessage(error),
      });
      return false;
    }

    if (!this.canStartLocalPlayback(requestId)) {
      addDebugTrace('audio', 'play cancelled by server audio while checking local file', { convUuid });
      return false;
    }

    if (this.localPlayingUuid === convUuid) {
      addDebugTrace('audio', 'play toggled off same uuid', { convUuid });
      await this.stopLocalTtsNow();
      return false;
    }

    await this.stopLocalTtsNow();
    if (!this.canStartLocalPlayback(requestId)) {
      return false;
    }

    let sound: Audio.Sound | null = null;
    try {
      sound = new Audio.Sound();
      const playbackSound = sound;
      // 先静默加载，再次确认没有服务端音频占用播放权，最后才开始回放。
      // 这样服务端音频在文件加载期间到达时，本地音频不会短暂抢播。
      await playbackSound.loadAsync({ uri: localUri }, { shouldPlay: false });
      if (!this.canStartLocalPlayback(requestId)) {
        await playbackSound.unloadAsync();
        return false;
      }
      playbackSound.setOnPlaybackStatusUpdate((status) => {
        if (!status.isLoaded) {
          return;
        }
        if (status.didJustFinish && this.localSound === playbackSound) {
          const finishedUuid = this.localPlayingUuid;
          this.localPlayingUuid = null;
          void playbackSound.unloadAsync();
          this.localSound = null;
          if (finishedUuid) {
            this.feedback.emitLocalTtsState('finished', finishedUuid);
          }
        }
      });
      this.localSound = playbackSound;
      this.localPlayingUuid = convUuid;
      await playbackSound.playAsync();
      if (!this.canStartLocalPlayback(requestId) || this.localSound !== playbackSound) {
        if (this.localSound === playbackSound) {
          await this.stopLocalTtsNow();
        }
        return false;
      }
      addDebugTrace('audio', 'playLocalTtsByUuid success', { convUuid, localUri });
      return true;
    } catch (error) {
      if (!this.canStartLocalPlayback(requestId)) {
        if (sound && this.localSound === sound) {
          this.localSound = null;
          this.localPlayingUuid = null;
        }
        if (sound) {
          try {
            await sound.unloadAsync();
          } catch {
            // 服务端抢占期间的清理失败不应覆盖在线音频处理。
          }
        }
        return false;
      }
      let fileSize: number | null = null;
      let wavHeader: string | null = null;
      try {
        const info = await FileSystem.getInfoAsync(localUri);
        const sizeValue = (info as { size?: number }).size;
        fileSize = typeof sizeValue === 'number' ? sizeValue : null;
      } catch {
        // ignore file stat errors for diagnostics
      }

      try {
        const base64 = await FileSystem.readAsStringAsync(localUri, {
          encoding: FileSystem.EncodingType.Base64,
        });
        const probeBytes = Buffer.from(base64.slice(0, 64), 'base64');
        const riff = probeBytes.toString('ascii', 0, 4);
        const wave = probeBytes.toString('ascii', 8, 12);
        wavHeader = `${riff}/${wave}`;
      } catch {
        wavHeader = 'probe_failed';
      }

      const errorMessage = getErrorMessage(error);
      addDebugTrace('audio', 'playLocalTtsByUuid failed on load/play', {
        convUuid,
        localUri,
        fileSize,
        wavHeader,
        error: errorMessage,
      });
      this.feedback.emitErrorText(
        `音频播放失败: ${errorMessage}${fileSize !== null ? ` (size=${fileSize}, header=${wavHeader || 'unknown'})` : ''}`,
      );
      this.localSound = null;
      this.localPlayingUuid = null;
      return false;
    }
  }

  async stopLocalTts() {
    this.localPlaybackRequestId += 1;
    await this.stopLocalTtsNow();
  }

  private async stopLocalTtsNow() {
    const sound = this.localSound;
    const stoppedUuid = this.localPlayingUuid;
    this.localSound = null;
    this.localPlayingUuid = null;

    if (sound) {
      try {
        await sound.stopAsync();
      } catch (error) {
        addDebugTrace('audio', 'stop local tts failed', { error: getErrorMessage(error) });
      }
      try {
        await sound.unloadAsync();
      } catch (error) {
        addDebugTrace('audio', 'unload local tts failed', { error: getErrorMessage(error) });
      }
    }

    if (stoppedUuid) {
      this.feedback.emitLocalTtsState('stopped', stoppedUuid);
    }
  }

  async setRecordingActive(active: boolean): Promise<void> {
    this.recordingActive = active;
    if (!active) return;
    for (const uuid of this.openServerMessages) this.mutedServerMessages.add(uuid);
    this.stopServerAudio();
    this.onServerAudioFinished(undefined, false);
    await this.stopLocalTts();
  }

  private hasServerAudioPriority() {
    return this.serverAudioPlaying || this.pendingServerAudioChunks > 0;
  }

  isServerAudioActive() {
    return this.hasServerAudioPriority();
  }

  private canStartLocalPlayback(requestId: number) {
    return requestId === this.localPlaybackRequestId
      && !this.hasServerAudioPriority()
      && !this.stopRequested
      && !this.recordingActive;
  }

  onAgentStateChanged(state: string) {
    this.feedback.emitAgentThinking(state === 'thinking');
  }

  onAgentMessage(payload: AgentMessagePayload, receipt?: PlaybackReceipt) {
    // 消息级幂等：服务端 at-least-once 重发的重复分片在入口直接跳过，
    // 展示与音频两条路径都不再处理（若只在展示路径去重，重复音频仍会被串行链消费）。
    if (this.isDuplicatePacket(payload.uuid || `agent-${Date.now()}`, payload)) {
      return;
    }
    const uuid = payload.uuid || '';
    this.openServerMessages.add(uuid);
    if (this.recordingActive) this.mutedServerMessages.add(uuid);
    let serverAudioPreemption = Promise.resolve();
    const claimsPlayback = !!payload.audio && !this.recordingActive && !this.mutedServerMessages.has(uuid);
    if (claimsPlayback) {
      // 在异步消息链开始处理前先占用在线音频优先权，关闭点击回放及其加载竞态。
      this.pendingServerAudioChunks += 1;
      this.localPlaybackRequestId += 1;
      // 调用时会同步摘除当前回放状态，异步部分负责真正 stop/unload。
      serverAudioPreemption = Promise.all([this.stopLocalTtsNow(), this.stopUserVoicePlayback()]).then(() => undefined);
    }
    // 音频聚合与尾包落盘不进入展示/播放串行链，后续句子即使尚未展示也能立即保存。
    const audioPersistence = this.persistAgentAudioOnArrival(payload);
    // 展示和音频作为同一个串行单元处理：第一句话在空闲链上立即显示并开始播放；
    // 后续句话则等待上一句话播放完成后，才显示文字/表情并开始播放自己的音频。
    this.incomingMessageChain = this.incomingMessageChain.then(async () => {
      try {
        this.handleAgentMessageDisplay(payload);
        await this.handleAgentMessageAudio(payload, serverAudioPreemption, audioPersistence);
      } catch (error) {
        this.mutedServerMessages.add(uuid);
        this.onServerAudioFinished(uuid, false);
        addDebugTrace('agent', 'handleAgentMessage failed', { error: getErrorMessage(error) });
      } finally {
        if (claimsPlayback) this.pendingServerAudioChunks -= 1;
      }
      if (!payload.is_final_package) return;
      // 录音抢占、页面故障或等待超时都不能冒充播完。当前聊天没有关闭自动播放的用户设置。
      const completed = !payload.audio_error && this.completedUuid === uuid && !this.mutedServerMessages.has(uuid);
      this.completedUuid = null;
      this.openServerMessages.delete(uuid);
      this.mutedServerMessages.delete(uuid);
      receipt?.(completed ? 'completed' : 'stopped');
    });
  }

  async processLlmRequest(
    payload: Record<string, unknown>, onDelta?: (text: string) => void | Promise<void>, signal?: AbortSignal,
  ) {
    const requestId = String(payload.request_id || '');
    if (!requestId) {
      return null;
    }

    try {
      const modelType = String(payload.type || '').trim();
      if (!modelType) {
        return { request_id: requestId, error: 'missing model type' };
      }
      const cfg = await getModuleConfig(modelType);
      if (!cfg || !cfg.enabled || !cfg.apiKey) {
        return { request_id: requestId, error: 'no api key configured on client' };
      }
      if (!cfg.baseUrl) {
        return { request_id: requestId, error: 'LLM 配置不完整，请在 LLM 模型设置中重新保存' };
      }
      if (!cfg.model) {
        return { request_id: requestId, error: 'missing provider info' };
      }

      let cachedParams: Record<string, unknown> = {};
      if (cfg.paramsText) {
        try {
          const parsed = JSON.parse(cfg.paramsText);
          if (typeof parsed === 'object' && parsed !== null && !Array.isArray(parsed)) {
            cachedParams = parsed as Record<string, unknown>;
          }
        } catch {
          // 损坏的参数缓存不应阻断请求。
        }
      }
      const caps = cfg.modelCapabilities ?? {};
      const requiredKind = String(payload.model_kind || 'llm').trim().toLowerCase();
      const useJson = Boolean(payload.use_json);
      const enableThinking = Boolean(payload.enable_thinking);
      const requirementError = validateClientModelRequirements({
        requiredKind,
        configuredKind: cfg.modelKind,
        requiresJson: useJson,
        requiresThinking: enableThinking,
        canUseJson: Boolean(caps.can_use_json),
        canEnableThinking: Boolean(caps.can_enable_thinking),
      });
      if (requirementError) {
        return { request_id: requestId, error: requirementError };
      }
      const body = buildChatCompletionsPayload({
        prompt: payload.prompt,
        messages: payload.messages,
        modelKind: requiredKind,
        model: cfg.model,
        params: { ...((payload.params || {}) as Record<string, unknown>), ...cachedParams },
        enableThinking,
        useJson,
        imageBase64: typeof payload.image_base64 === 'string' ? payload.image_base64 : undefined,
      });
      if (payload.stream === true) {
        body.stream = true;
        body.stream_options = { include_usage: true };
      }
      const result = await callLlmProvider({
        url: `${cfg.baseUrl.replace(/\/+$/, '')}/chat/completions`,
        apiKey: cfg.apiKey,
        body,
        onDelta, signal,
      });
      const jsonError = validateJsonResponse(result.content, useJson);
      if (jsonError) {
        return { request_id: requestId, error: jsonError };
      }
      return { request_id: requestId, content: result.content, usage: result.usage ?? null };
    } catch (error) {
      return { request_id: requestId, error: error instanceof Error ? error.message : String(error) };
    }
  }

  async getLlmMode() {
    const cfg = await getLlmModulesConfig();
    return {
      stream: true,
      messages: true,
      types: Object.entries(cfg)
        .filter(([, entry]) => entry.enabled)
        .map(([key]) => key),
    };
  }

  private isDuplicatePacket(convUuid: string, payload: AgentMessagePayload): boolean {
    // 新包用消息内序号区分内容相同的合法音频块；旧服务端没有序号时保留原判断。
    const signature = typeof payload.packet_sequence === 'number'
      && Number.isSafeInteger(payload.packet_sequence) && payload.packet_sequence >= 0
      ? `sequence:${payload.packet_sequence}`
      : `content:${[
      payload.text || '',
      payload.audio || '',
      payload.expression || '',
      payload.is_final_package ? 'F' : '',
    ].join('|')}`;

    let seen = this.seenPacketsByUuid.get(convUuid);
    if (!seen) {
      seen = new Set();
      this.seenPacketsByUuid.set(convUuid, seen);
      // 防止 uuid 集合无限增长：超出上限时按插入顺序淘汰最旧的 uuid
      if (this.seenPacketsByUuid.size > MessageProcessor.MAX_TRACKED_MESSAGES) {
        const oldestKey = this.seenPacketsByUuid.keys().next().value;
        if (oldestKey !== undefined) {
          this.seenPacketsByUuid.delete(oldestKey);
        }
      }
    }
    if (seen.has(signature)) {
      addDebugTrace('agent', 'duplicate agent_message packet skipped', { uuid: convUuid });
      return true;
    }
    seen.add(signature);
    return false;
  }

  private handleAgentMessageDisplay(payload: AgentMessagePayload) {
    const convUuid = payload.uuid || `agent-${Date.now()}`;
    const displayInChat = payload.display_in_chat !== false;

    if (!displayInChat) {
      this.transientMessageUuids.add(convUuid);
    }

    if (displayInChat && payload.text && payload.text.trim().length > 0) {
      this.feedback.emitAgentMessage({
        uuid: convUuid,
        text: payload.text,
        expression: payload.expression || undefined,
        is_final_package: payload.is_final_package,
        audio_error: payload.audio_error,
        error_code: payload.error_code,
        display_in_chat: payload.display_in_chat,
        is_ephemeral: payload.is_ephemeral,
      });
    } else {
      this.feedback.emitAgentMessage({
        uuid: convUuid,
        expression: payload.expression || undefined,
        is_final_package: payload.is_final_package,
        audio_error: payload.audio_error,
        error_code: payload.error_code,
        display_in_chat: payload.display_in_chat,
        is_ephemeral: payload.is_ephemeral,
      });
    }
  }

  private async handleAgentMessageAudio(
    payload: AgentMessagePayload,
    serverAudioPreemption: Promise<void>,
    audioPersistence: Promise<string | null>,
  ) {
    const convUuid = payload.uuid || `agent-${Date.now()}`;
    const audioChunk = payload.audio || '';

    await serverAudioPreemption;
    const mayPlay = () => !this.recordingActive && !this.mutedServerMessages.has(payload.uuid || '') && !this.stopRequested;
    if (audioChunk && mayPlay() && (this.localPlayingUuid || this.localSound)) {
      await this.stopLocalTtsNow();
    }
    if (audioChunk && mayPlay()) {
      if (this.playingUuid && this.playingUuid !== convUuid) {
        // 断线时旧句可能没有尾包，不能将它的后续播放回调交给新句。
        this.stopServerAudio();
        this.onServerAudioFinished(undefined, false);
      }
      this.playingUuid = convUuid;
      this.serverAudioPlaying = true;
      this.feedServerAudioChunk(audioChunk, false, convUuid);
    }

    if (payload.is_final_package) {
      if (mayPlay()) this.feedServerAudioChunk('', true, convUuid);
      const isTransient = this.transientMessageUuids.has(convUuid);
      if (payload.audio_error) {
        addDebugTrace('audio', 'server audio stream ended with error', {
          convUuid,
          errorCode: payload.error_code || 'UNKNOWN',
        });
      } else {
        const savedUri = await audioPersistence;
        if (savedUri && !isTransient) {
          // 此时该句已经轮到展示，避免提前发送 audio 更新而创建空白气泡。
          this.feedback.emitAgentMessage({
            uuid: convUuid,
            audio: savedUri,
          });
        }
      }
      // 落盘可能早于该句展示，临时消息状态由展示阶段在尾包处统一清理。
      this.transientMessageUuids.delete(convUuid);
      // 尾包仅表示数据收齐；前后台都须等本地播放结束，才能释放回放权限。
      // 结束回执丢失时沿用超时兜底，回放入口不通过强制停播掩盖状态失步。
      if (mayPlay()) await this.waitForServerAudioFinished();
    }
  }

  private persistAgentAudioOnArrival(payload: AgentMessagePayload): Promise<string | null> {
    const convUuid = payload.uuid || `agent-${Date.now()}`;
    const audioChunk = payload.audio || '';

    if (payload.is_ephemeral) {
      // 触摸快速反射没有聊天气泡和历史回放入口，只播放，不持久化。
      this.audioChunksByUuid.delete(convUuid);
      return Promise.resolve(null);
    }

    if (audioChunk) {
      const list = this.audioChunksByUuid.get(convUuid) || [];
      list.push(audioChunk);
      this.audioChunksByUuid.set(convUuid, list);
    }

    if (!payload.is_final_package) {
      return Promise.resolve(null);
    }
    const completedChunks = this.audioChunksByUuid.get(convUuid) || [];
    this.audioChunksByUuid.delete(convUuid);
    if (payload.audio_error) {
      return Promise.resolve(null);
    }
    return this.saveAudioToLocal(convUuid, completedChunks);
  }

  onServerAudioFinished(uuid = this.playingUuid, completed = true) {
    if (uuid !== this.playingUuid) return;
    if (uuid && !completed) this.mutedServerMessages.add(uuid);
    this.completedUuid = completed ? uuid : null;
    this.playingUuid = null;
    this.serverAudioPlaying = false;
    const waiters = this.serverAudioFinishWaiters.splice(0);
    for (const resolve of waiters) {
      resolve();
    }
  }

  private waitForServerAudioFinished(timeoutMs = 90000) {
    if (!this.serverAudioPlaying) {
      return Promise.resolve();
    }

    return new Promise<void>((resolve) => {
      const onFinished = () => {
        clearTimeout(timeoutId);
        const idx = this.serverAudioFinishWaiters.indexOf(onFinished);
        if (idx >= 0) {
          this.serverAudioFinishWaiters.splice(idx, 1);
        }
        resolve();
      };

      const timeoutId = setTimeout(() => {
        addDebugTrace('audio', 'waitForServerAudioFinished timeout', {
          timeoutMs,
        });
        this.onServerAudioFinished(undefined, false);
      }, timeoutMs);

      this.serverAudioFinishWaiters.push(onFinished);
    });
  }

  private startSendLoop() {
    if (this.sendLoopRunning) {
      return;
    }
    this.sendLoopRunning = true;
    this.stopRequested = false;
    addDebugTrace('send', 'start send loop', { queueLength: this.sendQueue.length });
    void this.runSendLoop();
  }

  private nextClientMsgId() {
    return `c-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;
  }

  private async runSendLoop() {
    while (!this.stopRequested) {
      if (this.sendQueue.length === 0) {
        this.sendLoopRunning = false;
        return;
      }

      const item = this.sendQueue[0];
      const durable = isDurableSendKind(item.kind);
      if (durable && item.kind !== 'voice' && Date.now() - item.enqueuedAtMs >= MAX_DURABLE_MESSAGE_AGE_MS) {
        this.failDeliveryUncertain(item, 'message exceeded the automatic delivery window');
        this.sendQueue.shift();
        continue;
      }

      const result = await this.sendOne(item);
      const tracksMessageStatus = durable && 'uuid' in item;

      if (result.ok) {
        addDebugTrace('send', 'send success', { kind: item.kind, queueLength: this.sendQueue.length });
        if (tracksMessageStatus) {
          this.feedback.emitMessageStatus(item.uuid, 'submitted');
          if(result.message_uuid) this.feedback.emitMessageIdentity?.(item.uuid,result.message_uuid);
        }
        this.sendQueue.shift();
        continue;
      }

      if (!durable) {
        addDebugTrace('send', 'transient event dropped after send failure', {
          kind: item.kind,
          error: result.error,
        });
        this.sendQueue.shift();
        continue;
      }

      if (result.drop || isTerminalSendError(result.error)) {
        addDebugTrace('send', 'send failed terminal', {
          kind: item.kind,
          error: result.error,
          drop: result.drop,
        });
        if (tracksMessageStatus) {
          this.feedback.emitMessageStatus(item.uuid, 'failed');
        }
        if (item.kind === 'image') {
          this.feedback.emitErrorText(getTerminalImageErrorText(result.error));
        }
        this.sendQueue.shift();
        continue;
      }

      const retryDelayMs = getSendRetryDelayMs(item.retryAttempt);
      if (!canRetryDurableMessage(item.retryAttempt, item.enqueuedAtMs, retryDelayMs)) {
        this.failDeliveryUncertain(item, result.error || 'delivery acknowledgement was not received');
        this.sendQueue.shift();
        continue;
      }
      item.retryAttempt += 1;
      addDebugTrace('send', 'send failed retry', {
        kind: item.kind,
        error: result.error,
        retryAttempt: item.retryAttempt,
        retryDelayMs,
      });
      if (tracksMessageStatus) {
        this.feedback.emitMessageStatus(item.uuid, 'waiting');
      }
      await new Promise((resolve) => setTimeout(resolve, retryDelayMs));
    }

    this.sendLoopRunning = false;
  }

  private failDeliveryUncertain(item: SendItem, reason: string) {
    addDebugTrace('send', 'durable message delivery is uncertain', {
      kind: item.kind,
      clientMsgId: item.clientMsgId,
      retryAttempt: item.retryAttempt,
      ageMs: Date.now() - item.enqueuedAtMs,
      code: 'DELIVERY_UNCERTAIN',
      reason,
    });
    if ('uuid' in item) {
      this.feedback.emitMessageStatus(item.uuid, 'failed');
    }
    this.feedback.emitErrorText('[DELIVERY_UNCERTAIN] 消息发送结果无法确认，请检查会话后再重试。');
  }

  private async sendOne(item: SendItem): Promise<SendResult> {
    if (item.kind === 'text') {
      return this.networkClient.sendChat(item.text, false, item.clientMsgId);
    }
    if (item.kind === 'proactive') {
      return this.networkClient.sendChat(item.text, true, item.clientMsgId);
    }
    if (item.kind === 'image') {
      return this.networkClient.sendImage(item.imageUri, item.mimeType, item.clientMsgId);
    }
    if (item.kind === 'voice') return this.sendVoiceItem(item);
    if (item.kind === 'touch') {
      return this.networkClient.sendTouch(item.touchArea, item.clickFrequency, item.touchMeta, item.clientMsgId);
    }
    if (item.kind === 'image_selecting') {
      return this.networkClient.sendImageSelecting(item.clientMsgId);
    }
    if (item.kind === 'image_selecting_cancel') {
      return this.networkClient.sendImageSelectingCancel(item.clientMsgId);
    }
    return this.networkClient.sendTypingEvent(item.textLength, item.clientMsgId);
  }

  private async sendVoiceItem(item: Extract<SendItem, { kind: 'voice' }>): Promise<SendResult> {
    let began = false;
    try {
      const info = await FileSystem.getInfoAsync(item.localUri);
      const size = info.exists && 'size' in info ? info.size : 0;
      if (!size || size > 1024 * 1024) throw new Error('voice file unavailable or too large');
      const base64 = await FileSystem.readAsStringAsync(item.localUri, { encoding: FileSystem.EncodingType.Base64 });
      const raw = base64.replace(/^data:[^,]+,/, '').replace(/\s+/g, '');
      const chunks: string[] = [];
      for (let offset = 0; offset < raw.length; offset += 65536) chunks.push(raw.slice(offset, offset + 65536));
      if (chunks.length < 1 || chunks.length > 32) throw new Error('invalid voice chunk count');
      const operations: { payload: Record<string, unknown>; suffix: string }[] = [
        { payload: { phase: 'begin', upload_id: item.uuid, mime_type: 'audio/mp4', container: 'm4a', codec: 'aac_lc', byte_length: size, total_chunks: chunks.length }, suffix: 'begin' },
        ...chunks.map((audio, index) => ({ payload: { phase: 'chunk', upload_id: item.uuid, chunk_index: index, audio_base64: audio }, suffix: `chunk:${index}` })),
        { payload: { phase: 'finalize', upload_id: item.uuid }, suffix: 'finalize' },
      ];
      // 一次队列项持有整条语音。自动重试仅重放当前阶段，并共享首次 begin 的截止时刻。
      const deadline = Date.now() + VOICE_UPLOAD_BUDGET_MS;
      began = true;
      let retries = 0;
      for (const operation of operations) {
        while (!this.stopRequested) {
          const remainingMs = deadline - Date.now();
          if (remainingMs <= 0) return this.failVoiceUpload(item, 'voice upload budget exceeded');
          let result: SendResult;
          try {
            result = await this.networkClient.sendVoicePhase(operation.payload, `${item.uuid}:${operation.suffix}`, Math.min(5000, remainingMs));
          } catch (error) {
            result = { ok: false, error: getErrorMessage(error) };
          }
          if (this.stopRequested) return { ok: false, drop: true, error: 'stopped' };
          if (Date.now() >= deadline) return this.failVoiceUpload(item, 'voice upload budget exceeded');
          if (result.ok) {
            if (operation.suffix === 'finalize') {
              if (result.message_uuid) this.onVoiceFinalized?.(item.uuid, result.message_uuid, result.duration_ms);
              return result;
            }
            break;
          }
          if (result.drop) return this.failVoiceUpload(item, result.error || 'voice upload rejected');
          const delayMs = Math.min(getSendRetryDelayMs(retries++), Math.max(0, deadline - Date.now()));
          await new Promise((resolve) => setTimeout(resolve, delayMs));
        }
        if (this.stopRequested) return { ok: false, drop: true, error: 'stopped' };
      }
      return this.failVoiceUpload(item, 'voice upload incomplete');
    } catch (error) {
      return this.failVoiceUpload(item, getErrorMessage(error), began);
    }
  }

  private failVoiceUpload(item: Extract<SendItem, { kind: 'voice' }>, error: string, began = true): SendResult {
    // 不延长 UI 的 15 秒预算；断线时清理由服务端 TTL 兜底，不排队补发 abort。
    const cleanup = began
      ? this.networkClient.sendVoicePhase({ phase: 'abort', upload_id: item.uuid }, `${item.uuid}:abort`, 1000)
      : this.networkClient.sendVoiceRecordingCancelled(item.uuid);
    void cleanup.catch(() => undefined);
    this.feedback.emitErrorText(`语音发送失败：${error}`);
    return { ok: false, error, drop: true };
  }

  private async saveAudioToLocal(convUuid: string, chunks: string[]): Promise<string | null> {
    if (chunks.length === 0) {
      return null;
    }

    const baseDir = `${FileSystem.documentDirectory}tts_output`;
    const fileUri = `${baseDir}/${convUuid}.wav`;
    const mergedBase64 = mergeAudioChunksAsBase64(chunks);

    try {
      let saved:string;
      if(this.cache) saved=await this.cache.saveTts(convUuid,mergedBase64);
      else {
        await FileSystem.makeDirectoryAsync(baseDir,{intermediates:true});
        await FileSystem.writeAsStringAsync(fileUri,mergedBase64,{encoding:FileSystem.EncodingType.Base64});
        saved=fileUri;
      }
      this.audioPathByUuid.set(convUuid, saved);
      return saved;
    } catch (error) {
      const errorMessage = getErrorMessage(error);
      addDebugTrace('audio', 'save local audio failed', {
        convUuid,
        baseDir,
        fileUri,
        chunkCount: chunks.length,
        mergedBase64Length: mergedBase64.length,
        error: errorMessage,
      });
      this.feedback.emitErrorText(`本地音频保存失败: ${errorMessage}`);
      return null;
    }
  }
}
