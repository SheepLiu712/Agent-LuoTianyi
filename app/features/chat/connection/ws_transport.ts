import { AppState } from 'react-native';
import { server_config } from '../../../config/index';
import { AgentMessagePayload } from '../../../types/chat';
import { WSEventType } from './ws_events';
import { addDebugTrace } from '../../../utils/debug_trace';
import { AckResult, normalizeServerAck } from './ws_ack';

export type { AckResult } from './ws_ack';
export { normalizeServerAck } from './ws_ack';

const PLAYBACK_CAPABILITY = 'chat_playback_v1';
export const WS_CLIENT_CAPABILITIES = ['negative_ack_v1', PLAYBACK_CAPABILITY] as const;

export type PlaybackReceipt = (status: 'completed' | 'stopped' | 'skipped') => void;

interface ServerEnvelope {
  type?: string;
  payload?: Record<string, unknown>;
  reply_to?: string;
}

interface AckWaiter {
  resolve: (result: AckResult) => void;
  timer: ReturnType<typeof setTimeout>;
}

type ChatReadiness = 'ready' | 'auth_rejected' | 'stopped' | 'timeout';

interface WebSocketTransportOptions {
  ownershipRetryBudgetMs?: number;
  expectedCharacterId: string;
}

export interface WsCallbacks {
  onAgentMessage: (payload: AgentMessagePayload, receipt?: PlaybackReceipt) => void;
  onAgentStateChanged: (state: string) => void;
  onHistoryEvent?: (type:string,payload:Record<string,unknown>) => void;
  prepareOutgoing?: (type:string,id:string,payload:Record<string,unknown>) => Promise<void>;
  confirmOutgoing?: (id:string,payload:Record<string,unknown>) => Promise<void>;

  onError: (errorText: string) => void;

  onLlmRequest?: (
    payload: Record<string, unknown>, onDelta?: (text: string) => void | Promise<void>, signal?: AbortSignal,
  ) => Promise<Record<string, unknown> | null>;
  getLlmMode?: () => Promise<{ types: string[]; stream?: boolean; messages?: boolean }>;
  onChatReady?: (payload: { characterId: string; interactionId: string }) => void;
}

export class WebSocketTransport {
  private ws: WebSocket | null = null;
  private llmControllers = new Map<string, AbortController>();
  private readonly username: string;
  private readonly token: string;
  private readonly callbacks: WsCallbacks;
  private readonly ackWaiters = new Map<string, AckWaiter>();
  private readonly callSwitchWaiters = new Map<string, {
    resolve: () => void;
    reject: (error: Error) => void;
    timeout: ReturnType<typeof setTimeout>;
    characterId: string;
    socketEpoch: number;
  }>();
  private readonly heartbeatIntervalMs = 10000;
  private heartbeatTimer: ReturnType<typeof setInterval> | null = null;
  private pingId = 0;
  private reconnectAttempts = 0;
  private reconnectTimer: ReturnType<typeof setTimeout> | null = null;
  private reconnectDueAt: number | null = null;
  private reconnectDelayMs: number | null = null;
  private reconnectPausedForBackground = false;
  private hasNotifiedReconnectStruggle = false;
  private appStateSubscription: { remove: () => void } | null = null;
  private isStopped = true;
  private isConnected = false;
  private isAuthed = false;
  private authRejected = false;
  private isChatReady = false;
  private ownershipRejected = false;
  private ownershipRetryDeadlineMs: number | null = null;
  private socketEpoch = 0;
  private playbackEpoch: number | null = null;
  private clientMode = { types: [] as string[] }; // 服务端当前客户端委托类型列表（随连接重置）

  constructor(
    username: string,
    token: string,
    callbacks: WsCallbacks,
    private readonly options: WebSocketTransportOptions,
  ) {
    this.username = username;
    this.token = token;
    this.callbacks = callbacks;
  }

  private isBackgrounded() {
    return AppState.currentState !== 'active';
  }

  private describeWebSocketEvent(event: unknown) {
    if (!event || typeof event !== 'object') {
      return { rawType: typeof event, rawValue: String(event) };
    }

    const eventRecord = event as Record<string, unknown>;
    const target = eventRecord.target as Record<string, unknown> | undefined;
    const currentTarget = eventRecord.currentTarget as Record<string, unknown> | undefined;

    return {
      eventType: typeof eventRecord.type === 'string' ? eventRecord.type : undefined,
      message: typeof eventRecord.message === 'string' ? eventRecord.message : undefined,
      code: typeof eventRecord.code === 'number' ? eventRecord.code : undefined,
      reason: typeof eventRecord.reason === 'string' ? eventRecord.reason : undefined,
      wasClean: typeof eventRecord.wasClean === 'boolean' ? eventRecord.wasClean : undefined,
      readyState: typeof target?.readyState === 'number' ? target.readyState : undefined,
      targetUrl: typeof target?.url === 'string' ? target.url : undefined,
      currentTargetUrl: typeof currentTarget?.url === 'string' ? currentTarget.url : undefined,
      keys: Object.keys(eventRecord),
    };
  }

  private handleAppStateChange = (nextAppState: string) => {
    addDebugTrace('ws', 'app state change', {
      nextAppState,
      isConnected: this.isConnected,
      isAuthed: this.isAuthed,
      hasReconnectTimer: !!this.reconnectTimer,
      reconnectPausedForBackground: this.reconnectPausedForBackground,
      reconnectDueAt: this.reconnectDueAt,
    });

    if (nextAppState === 'active') {
      this.resumeReconnectIfNeeded();
      return;
    }

    this.pauseReconnectIfNeeded();
  };

  start() {
    this.isStopped = false;
    this.authRejected = false;
    this.isChatReady = false;
    this.ownershipRejected = false;
    this.ownershipRetryDeadlineMs = this.options.ownershipRetryBudgetMs === undefined
      ? null
      : Date.now() + Math.max(0, this.options.ownershipRetryBudgetMs);
    addDebugTrace('ws', 'start transport', { username: this.username });
    if (!this.appStateSubscription) {
      this.appStateSubscription = AppState.addEventListener('change', this.handleAppStateChange);
    }
    this.connect();
  }

  stop() {
    this.socketEpoch += 1;
    this.isStopped = true;
    this.isConnected = false;
    this.isAuthed = false;
    this.isChatReady = false;
    this.hasNotifiedReconnectStruggle = false;
    addDebugTrace('ws', 'stop transport');
    this.clearReconnectTimer();
    this.stopHeartbeat();
    this.rejectAllWaiters('websocket stopped', {
      code: 'TRANSPORT_STOPPED',
      retryable: false,
      drop: true,
    });
    this.rejectCallSwitchWaiters(new Error('CHAT_TRANSPORT_STOPPED'));
    this.reconnectPausedForBackground = false;
    this.reconnectDueAt = null;
    this.reconnectDelayMs = null;
    if (this.appStateSubscription) {
      this.appStateSubscription.remove();
      this.appStateSubscription = null;
    }
    if (this.ws) {
      this.ws.onopen = null;
      this.ws.onclose = null;
      this.ws.onerror = null;
      this.ws.onmessage = null;
      this.ws.close();
      this.ws = null;
    }
  }

  async prepareCallSwitch(clientRequestId: string, characterId: string, timeoutMs = 10_000): Promise<void> {
    const readiness = await this.waitUntilChatReady(timeoutMs);
    if (readiness !== 'ready') throw new Error(readiness === 'auth_rejected' ? 'AUTH_REJECTED' : 'CHAT_TRANSPORT_UNAVAILABLE');
    if (this.callSwitchWaiters.has(clientRequestId)) throw new Error('CALL_SWITCH_ALREADY_PENDING');
    await new Promise<void>((resolve, reject) => {
      const timeout = setTimeout(() => {
        this.callSwitchWaiters.delete(clientRequestId);
        reject(new Error('CALL_SWITCH_TIMEOUT'));
      }, timeoutMs);
      this.callSwitchWaiters.set(clientRequestId, {
        resolve,
        reject,
        timeout,
        characterId,
        socketEpoch: this.socketEpoch,
      });
      if (!this.sendRaw({
        protocol: 'call.v1',
        type: 'call.switch_prepare',
        client_request_id: clientRequestId,
        character_id: characterId,
      })) {
        clearTimeout(timeout);
        this.callSwitchWaiters.delete(clientRequestId);
        reject(new Error('CHAT_TRANSPORT_UNAVAILABLE'));
      }
    });
  }

  async waitForChatReady(timeoutMs = 10_000): Promise<boolean> {
    return (await this.waitUntilChatReady(timeoutMs)) === 'ready';
  }

  async submitUserText(message: string, isProactive = false, ackTimeout = 10000, clientMsgId?: string): Promise<AckResult> {
    const payload: Record<string, unknown> = { message };
    if (isProactive) {
      payload.is_proactive = true;
    }
    this.clientMode = await this.callbacks.getLlmMode?.() || this.clientMode;
    payload.llm_mode = { ...this.clientMode };
    return this.sendWithAck(WSEventType.USER_TEXT, payload, ackTimeout, clientMsgId);
  }

  async submitUserImage(
    imageBase64: string,
    mimeType: string,
    imageClientPath: string,
    ackTimeout = 10000,
    clientMsgId?: string,
  ): Promise<AckResult> {
    const payload: Record<string, unknown> = {
      image_base64: imageBase64,
      mime_type: mimeType,
      image_client_path: imageClientPath,
    };
    this.clientMode = await this.callbacks.getLlmMode?.() || this.clientMode;
    payload.llm_mode = { ...this.clientMode };
    return this.sendWithAck(WSEventType.USER_IMAGE, payload, ackTimeout, clientMsgId);
  }

  async submitUserTyping(textLength: number, ackTimeout = 5000, clientMsgId?: string): Promise<AckResult> {
    return this.sendWithAck(
      WSEventType.USER_TYPING,
      { is_typing: true, text_length: textLength },
      ackTimeout,
      clientMsgId,
    );
  }

  async submitUserTouch(
    touchArea: string | string[],
    clickFrequency?: Record<string, number>,
    touchMeta?: Record<string, unknown>,
    ackTimeout = 5000,
    clientMsgId?: string,
  ): Promise<AckResult> {
    const payload: Record<string, unknown> = {};
    if (typeof touchArea === 'string') {
      payload.touch_area = touchArea;
    } else {
      payload.touchArea = touchArea;
    }
    if (clickFrequency) {
      payload.click_frequency = clickFrequency;
    }
    if (touchMeta) {
      Object.assign(payload, touchMeta);
    }
    return this.sendWithAck(WSEventType.USER_TOUCH, payload, ackTimeout, clientMsgId);
  }

  async submitUserImageSelecting(ackTimeout = 5000, clientMsgId?: string): Promise<AckResult> {
    return this.sendWithAck(WSEventType.USER_IMAGE_SELECTING, {}, ackTimeout, clientMsgId);
  }

  async submitUserImageSelectingCancel(ackTimeout = 5000, clientMsgId?: string): Promise<AckResult> {
    return this.sendWithAck(WSEventType.USER_IMAGE_SELECTING_CANCEL, {}, ackTimeout, clientMsgId);
  }

  async submitVoiceRecordingStarted(recordingId: string, ackTimeout = 5000, clientMsgId?: string) {
    return this.sendWithAck(WSEventType.USER_VOICE_RECORDING_STARTED, { recording_id: recordingId }, ackTimeout, clientMsgId);
  }

  async submitVoiceRecordingCancelled(recordingId: string, ackTimeout = 5000, clientMsgId?: string) {
    return this.sendWithAck(WSEventType.USER_VOICE_RECORDING_CANCELLED, { recording_id: recordingId }, ackTimeout, clientMsgId);
  }

  async submitVoicePhase(payload: Record<string, unknown>, ackTimeout = 5000, clientMsgId?: string) {
    // 清理仅在当前已认证连接上尝试，避免重连后迟到的 abort 删除手工重试的新会话。
    if (payload.phase === 'abort' && (!this.isConnected || !this.isAuthed || this.isStopped)) {
      return { ok: false, request_id: clientMsgId || '', error: 'websocket not ready', drop: true };
    }
    return this.sendWithAck(WSEventType.USER_VOICE, payload, ackTimeout, clientMsgId, ackTimeout);
  }

  private connect() {
    if (this.isStopped) {
      return;
    }

    const wsUrl = this.buildWsUrl(server_config.BASE_URL);
    const previous = this.ws;
    const epoch = ++this.socketEpoch;
    const socket = new WebSocket(wsUrl);
    this.ws = socket;
    if (previous && previous !== socket) {
      previous.onopen = null;
      previous.onclose = null;
      previous.onerror = null;
      previous.onmessage = null;
      try { previous.close(); } catch { /* The new epoch already owns the transport. */ }
    }
    const current = () => !this.isStopped && epoch === this.socketEpoch && this.ws === socket;

    socket.onopen = () => {
      if (!current()) return;
      this.isConnected = true;
      this.isChatReady = false;
      this.clientMode = { types: [] };
      this.reconnectAttempts = 0;
      this.sendAuth();
      this.startHeartbeat();
    };

    socket.onmessage = (event) => {
      if (!current()) return;
      this.handleServerMessage(event.data, epoch);
    };

    socket.onerror = (event) => {
      if (!current()) return;
      // 瞬时网络抖动/服务器短暂不可用都会触发 onerror，随后 onclose 会自动重连。
      // 这里不直接向用户抛"连接错误"，避免在自动重连自愈期间刷出多条错误气泡（Bug#10）。
      // 持续重连失败时的提示由 notifyReconnectStruggleIfNeeded 在 onclose 中统一给出。
      const detail = this.describeWebSocketEvent(event);
      addDebugTrace('ws', 'onerror', detail);
    };

    socket.onclose = (event) => {
      if (!current()) return;
      const detail = this.describeWebSocketEvent(event);
      addDebugTrace('ws', 'onclose', detail);
      this.isConnected = false;
      this.isAuthed = false;
      this.isChatReady = false;
      this.stopHeartbeat();
      this.rejectAllWaiters('websocket disconnected', {
        code: 'DISCONNECTED',
        retryable: true,
        drop: false,
      });
      if (this.isStopped) {
        return;
      }
      if (!this.canReconnectAfterClose()) {
        addDebugTrace('ws', 'reconnect suppressed after authentication rejection');
        return;
      }

      if (this.isBackgrounded()) {
        this.deferReconnectWhileBackgrounded();
        return;
      }

      this.scheduleReconnect();
      this.notifyReconnectStruggleIfNeeded();
    };
  }

  private deferReconnectWhileBackgrounded() {
    const delay = Math.min(2 ** Math.max(this.reconnectAttempts, 1), 30) * 1000;
    this.reconnectAttempts += 1;
    this.reconnectPausedForBackground = true;
    this.reconnectDelayMs = delay;
    this.reconnectDueAt = Date.now() + delay;
    addDebugTrace('ws', 'defer reconnect while backgrounded', {
      delayMs: delay,
      reconnectAttempts: this.reconnectAttempts,
      reconnectDueAt: this.reconnectDueAt,
    });
  }

  private clearReconnectTimer() {
    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
  }

  private armReconnectTimer(delayMs: number) {
    this.clearReconnectTimer();
    this.reconnectPausedForBackground = false;
    this.reconnectDelayMs = delayMs;
    this.reconnectDueAt = Date.now() + delayMs;
    addDebugTrace('ws', 'arm reconnect timer', {
      delayMs,
      reconnectAttempts: this.reconnectAttempts,
      reconnectDueAt: this.reconnectDueAt,
    });
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = null;
      this.reconnectDueAt = null;
      this.reconnectDelayMs = null;
      this.connect();
    }, delayMs);
  }

  private scheduleReconnect() {
    const delay = Math.min(2 ** Math.max(this.reconnectAttempts, 1), 30) * 1000;
    if (this.ownershipRejected && this.ownershipRetryDeadlineMs !== null) {
      const remainingMs = this.ownershipRetryDeadlineMs - Date.now();
      if (remainingMs <= 0) {
        addDebugTrace('ws', 'ownership retry budget exhausted');
        return;
      }
      this.reconnectAttempts += 1;
      this.armReconnectTimer(Math.min(delay, remainingMs));
      return;
    }
    this.reconnectAttempts += 1;
    this.armReconnectTimer(delay);
  }

  private notifyReconnectStruggleIfNeeded() {
    // 仅当连续多次重连失败（指数退避累计约 14 秒）时，温和提示一次，
    // 避免瞬时抖动刷出多条"连接错误"。重连成功或 stop 后重置，下次断线可再次提示。
    if (this.isBackgrounded() || this.hasNotifiedReconnectStruggle) {
      return;
    }
    if (this.reconnectAttempts >= 3) {
      this.hasNotifiedReconnectStruggle = true;
      this.callbacks.onError('网络连接不稳定，正在自动重连…');
    }
  }

  private pauseReconnectIfNeeded() {
    if (!this.reconnectTimer) {
      return;
    }

    const remainingMs = Math.max((this.reconnectDueAt || Date.now()) - Date.now(), 0);
    this.clearReconnectTimer();
    this.reconnectPausedForBackground = true;
    this.reconnectDelayMs = remainingMs;
    this.reconnectDueAt = Date.now() + remainingMs;
    addDebugTrace('ws', 'pause reconnect while backgrounded', {
      remainingMs,
      reconnectAttempts: this.reconnectAttempts,
    });
  }

  private resumeReconnectIfNeeded() {
    if (!this.isStopped && this.reconnectPausedForBackground && !this.reconnectTimer) {
      const delayMs = Math.max(this.reconnectDelayMs ?? 0, 0);
      addDebugTrace('ws', 'resume reconnect on foreground', {
        delayMs,
        reconnectAttempts: this.reconnectAttempts,
      });
      this.armReconnectTimer(delayMs);
    }
  }

  private buildWsUrl(baseUrl: string) {
    if (baseUrl.startsWith('https://')) {
      return `wss://${baseUrl.slice('https://'.length).replace(/\/$/, '')}/chat_ws`;
    }
    if (baseUrl.startsWith('http://')) {
      return `ws://${baseUrl.slice('http://'.length).replace(/\/$/, '')}/chat_ws`;
    }
    throw new Error('base_url must start with http:// or https://');
  }

  private sendAuth() {
    this.sendRaw({
      type: WSEventType.USER_AUTH,
      client_msg_id: `auth-${Date.now()}`,
      ts: Date.now(),
      payload: {
        username: this.username,
        token: this.token,
        capabilities: [...WS_CLIENT_CAPABILITIES],
      },
    });
  }

  private startHeartbeat() {
    this.stopHeartbeat();
    this.heartbeatTimer = setInterval(() => {
      if (!this.isConnected || !this.isAuthed) {
        return;
      }
      this.pingId += 1;
      this.sendRaw({
        type: WSEventType.HB_PING,
        client_msg_id: `ping-${this.pingId}`,
        ts: Date.now(),
        payload: { ping_id: this.pingId },
      });
    }, this.heartbeatIntervalMs);
  }

  private stopHeartbeat() {
    if (this.heartbeatTimer) {
      clearInterval(this.heartbeatTimer);
      this.heartbeatTimer = null;
    }
  }

  private async waitUntilReady(
    timeoutMs = 10000,
  ): Promise<'ready' | 'auth_rejected' | 'stopped' | 'timeout'> {
    const start = Date.now();
    while (!this.isStopped && (!this.isConnected || !this.isAuthed)) {
      if (this.authRejected) {
        return 'auth_rejected';
      }
      if (Date.now() - start >= timeoutMs) {
        addDebugTrace('ws', 'waitUntilReady timeout', {
          waitedMs: Date.now() - start,
          isConnected: this.isConnected,
          isAuthed: this.isAuthed,
        });
        return 'timeout';
      }
      await new Promise((resolve) => setTimeout(resolve, Math.min(80, Math.max(0, timeoutMs - (Date.now() - start)))));
    }
    if (this.authRejected) {
      return 'auth_rejected';
    }
    if (this.isStopped) {
      return 'stopped';
    }
    return 'ready';
  }

  private async waitUntilChatReady(timeoutMs = 10000): Promise<ChatReadiness> {
    const start = Date.now();
    while (!this.isStopped && !this.isChatReady) {
      if (this.authRejected) return 'auth_rejected';
      if (Date.now() - start >= timeoutMs) return 'timeout';
      await new Promise((resolve) => setTimeout(resolve, Math.min(80, Math.max(0, timeoutMs - (Date.now() - start)))));
    }
    if (this.authRejected) return 'auth_rejected';
    if (this.isStopped) return 'stopped';
    return 'ready';
  }

  private canReconnectAfterClose() {
    return !this.authRejected;
  }

  private async sendWithAck(
    eventType: string,
    payload: Record<string, unknown>,
    timeoutMs: number,
    clientMsgId?: string,
    totalBudgetMs?: number,
  ): Promise<AckResult> {
    const requestId = clientMsgId || `c-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;

    const deadline = totalBudgetMs === undefined ? undefined : Date.now() + Math.max(0, totalBudgetMs);
    const readiness = await this.waitUntilChatReady(totalBudgetMs === undefined ? undefined : Math.min(10000, totalBudgetMs));
    if (deadline !== undefined) {
      timeoutMs = Math.min(timeoutMs, deadline - Date.now());
      if (timeoutMs <= 0) return { ok: false, request_id: requestId, error: 'voice operation budget exceeded', retryable: true, drop: false };
    }
    if (readiness !== 'ready') {
      const permanent = readiness === 'auth_rejected' || readiness === 'stopped';
      addDebugTrace('ack', 'sendWithAck blocked: websocket not ready', { eventType, requestId });
      return {
        ok: false,
        request_id: requestId,
        error: readiness === 'auth_rejected' ? 'authentication rejected' : 'websocket not ready',
        code: readiness === 'auth_rejected' ? 'AUTH_REJECTED' : 'NOT_READY',
        retryable: !permanent,
        drop: permanent,
      };
    }

    await this.callbacks.prepareOutgoing?.(eventType, requestId, payload);
    return new Promise<AckResult>((resolve) => {
      const timer = setTimeout(() => {
        this.ackWaiters.delete(requestId);
        addDebugTrace('ack', 'ack timeout', { eventType, requestId, timeoutMs });
        resolve({
          ok: false,
          request_id: requestId,
          error: 'Wait server ack timeout',
        });
      }, timeoutMs);

      this.ackWaiters.set(requestId, { resolve, timer });
      const sent = this.sendRaw({
        type: eventType,
        client_msg_id: requestId,
        ts: Date.now(),
        payload,
      });
      if (!sent) {
        clearTimeout(timer);
        this.ackWaiters.delete(requestId);
        resolve({
          ok: false,
          request_id: requestId,
          error: 'websocket disconnected before send',
          code: 'DISCONNECTED',
          retryable: true,
          drop: false,
        });
      }
    });
  }

  private sendRaw(message: Record<string, unknown>): boolean {
    if (!this.ws || this.ws.readyState !== WebSocket.OPEN) {
      addDebugTrace('ws', 'sendRaw skipped: socket not open', {
        readyState: this.ws?.readyState,
        type: String(message.type || ''),
      });
      return false;
    }
    try {
      this.ws.send(JSON.stringify(message));
      return true;
    } catch {
      addDebugTrace('ws', 'sendRaw failed', { type: String(message.type || '') });
      return false;
    }
  }

  private handleServerMessage(raw: unknown, socketEpoch = this.socketEpoch) {
    if (this.isStopped || socketEpoch !== this.socketEpoch) return;
    try {
      const envelope = JSON.parse(String(raw)) as ServerEnvelope;
      const eventType = envelope.type || '';
      const payload = envelope.payload || {};
      if (eventType === 'call.switch_ready') {
        const requestId = String((envelope as Record<string, unknown>).client_request_id || '');
        const characterId = String((envelope as Record<string, unknown>).character_id || '');
        const waiter = this.callSwitchWaiters.get(requestId);
        if (waiter && waiter.socketEpoch === socketEpoch && waiter.characterId !== characterId) {
          clearTimeout(waiter.timeout);
          this.callSwitchWaiters.delete(requestId);
          waiter.reject(new Error('CALL_SWITCH_REJECTED:CHARACTER_ID_MISMATCH'));
          return;
        }
        if (waiter && waiter.socketEpoch === socketEpoch) {
          clearTimeout(waiter.timeout);
          this.callSwitchWaiters.delete(requestId);
          waiter.resolve();
        }
        return;
      }
      if (eventType === WSEventType.SYSTEM_READY) {
        addDebugTrace('ws', 'recv system_ready');
        this.sendAuth();
        return;
      }

      if (eventType === WSEventType.AUTH_OK) {
        this.playbackEpoch = Array.isArray(payload.capabilities) && payload.capabilities.includes(PLAYBACK_CAPABILITY)
          ? socketEpoch : null;
        this.authRejected = false;
        this.isAuthed = true;
        this.reconnectAttempts = 0;
        this.hasNotifiedReconnectStruggle = false;
        return;
      }

      if (eventType === 'chat.ready') {
        const characterId = typeof payload.character_id === 'string' ? payload.character_id : '';
        const interactionId = typeof payload.interaction_id === 'string' ? payload.interaction_id : '';
        if (
          !this.isAuthed || characterId !== this.options.expectedCharacterId || !interactionId
          || payload.schema_version !== 1
        ) return;
        this.isChatReady = true;
        this.ownershipRejected = false;
        this.reconnectAttempts = 0;
        this.hasNotifiedReconnectStruggle = false;
        this.callbacks.onChatReady?.({ characterId, interactionId });
        return;
      }

      if (eventType === WSEventType.AUTH_ERROR) {
        this.isAuthed = false;
        this.authRejected = true;
        this.rejectAllWaiters(String(payload.message || 'authentication rejected'), {
          code: 'AUTH_REJECTED',
          retryable: false,
          drop: true,
        });
        addDebugTrace('ws', 'recv auth_error', { message: String(payload.message || '鉴权失败') });
        this.callbacks.onError(String(payload.message || '鉴权失败'));
        this.clearReconnectTimer();
        this.stopHeartbeat();
        try {
          this.ws?.close();
        } catch {
          // The close path already suppresses reconnect for rejected credentials.
        }
        return;
      }

      if(eventType === 'history.changed' || eventType === 'message.committed') {
        this.callbacks.onHistoryEvent?.(eventType,payload);return;
      }
      if(eventType === 'message.processing_failed') {this.callbacks.onError('消息已保存，但角色处理失败');return;}
      if (eventType === WSEventType.SERVER_ACK) {
        const replyTo = envelope.reply_to;
        if (replyTo && this.ackWaiters.has(replyTo)) {
          const waiter = this.ackWaiters.get(replyTo)!;
          clearTimeout(waiter.timer);
          this.ackWaiters.delete(replyTo);
          const result = normalizeServerAck(payload, replyTo);
          if(result.ok && payload.message_uuid && this.callbacks.confirmOutgoing) {
            void this.callbacks.confirmOutgoing(replyTo,payload).then(()=>waiter.resolve(result)).catch(error=>{
              this.callbacks.onError(String(error));waiter.resolve({ok:false,request_id:replyTo,error:String(error),drop:true});
            });
          } else waiter.resolve(result);
        }
        return;
      }

      if (eventType === WSEventType.AGENT_STATE_CHANGED) {
        this.callbacks.onAgentStateChanged(String(payload.state || 'waiting'));
        return;
      }

      if (eventType === WSEventType.LLM_CANCEL) {
        this.llmControllers.get(String(payload.request_id))?.abort();
        return;
      }
      if (eventType === WSEventType.LLM_REQUEST) {
        void this.handleLlmRequest(payload);
        return;
      }

      if (eventType === WSEventType.AGENT_MESSAGE) {
        const message = payload as AgentMessagePayload;
        const id = message.uuid;
        if (this.playbackEpoch === socketEpoch && message.is_final_package === true
          && message.playback_required === true && typeof id === 'string' && id.trim()) {
          // 缓存落盘、播放完成均可能跨过重连。旧回执只属于接收尾包的连接。
          let settled = false;
          this.callbacks.onAgentMessage(message, (status) => {
            if (settled || this.isStopped || !this.isAuthed || this.socketEpoch !== socketEpoch) return;
            settled = true;
            this.sendRaw({ type: `playback.${status}`, payload: { message_id: id } });
          });
        } else {
          this.callbacks.onAgentMessage(message);
        }
        return;
      }

      if (eventType === WSEventType.SERVER_ERROR) {
        if (
          (payload.code === 'INTERACTION_OWNED_BY_CALL' || payload.code === 'INTERACTION_FINALIZING') &&
          payload.retryable === true
        ) {
          this.ownershipRejected = true;
          this.isChatReady = false;
          addDebugTrace('ws', 'chat admission temporarily unavailable');
          return;
        }
        const requestId = String(payload.client_request_id || '');
        const switchWaiter = this.callSwitchWaiters.get(requestId);
        if (switchWaiter && switchWaiter.socketEpoch === socketEpoch) {
          clearTimeout(switchWaiter.timeout);
          this.callSwitchWaiters.delete(requestId);
          switchWaiter.reject(new Error(`CALL_SWITCH_REJECTED:${String(payload.code || 'UNKNOWN')}`));
          return;
        }
        addDebugTrace('ws', 'recv protocol error', { message: String(payload.message || '协议错误') });
        this.callbacks.onError(String(payload.message || '协议错误'));
      }
    } catch {
      addDebugTrace('ws', 'recv parse error');
      this.callbacks.onError('收到无法解析的 WebSocket 消息');
    }
  }

  private rejectCallSwitchWaiters(error: Error): void {
    for (const waiter of this.callSwitchWaiters.values()) {
      clearTimeout(waiter.timeout);
      waiter.reject(error);
    }
    this.callSwitchWaiters.clear();
  }

  private async handleLlmRequest(payload: Record<string, unknown>) {
    if (!this.callbacks.onLlmRequest) {
      return;
    }
    const requestId = String(payload.request_id);
    if (this.llmControllers.has(requestId)) throw new Error('重复的模型委托请求');
    const controller = new AbortController();
    this.llmControllers.set(requestId, controller);
    const socket = this.ws;
    let sequence = 0;
    const send = (result: Record<string, unknown>) => {
      if (controller.signal.aborted || !socket || socket !== this.ws || socket.readyState !== 1) {
        throw new Error('模型委托连接已失效');
      }
      socket.send(JSON.stringify({ type: WSEventType.LLM_RESPONSE, ts: Date.now(), payload: result }));
    };
    try {
      const onDelta = async (delta: string) => {
        send({ request_id: requestId, sequence: sequence++, delta });
      };
      const result = await this.callbacks.onLlmRequest(payload, onDelta, controller.signal);
      if (!result || controller.signal.aborted) return;
      send(payload.stream === true ? { ...result, sequence, done: true } : result);
    } catch (error) {
      if (!controller.signal.aborted && socket === this.ws && socket?.readyState === 1) {
        addDebugTrace('llm', 'llm_request handler failed', { error: String(error) });
        send({ request_id: requestId, error: String(error) });
      }
    } finally {
      if (this.llmControllers.get(requestId) === controller) this.llmControllers.delete(requestId);
    }
  }

  private rejectAllWaiters(
    errorText: string,
    options: Pick<AckResult, 'code' | 'retryable' | 'drop'> = {},
  ) {
    for (const controller of this.llmControllers.values()) controller.abort();
    this.llmControllers.clear();
    addDebugTrace('ack', 'reject all waiters', { count: this.ackWaiters.size, errorText });
    for (const [requestId, waiter] of this.ackWaiters.entries()) {
      clearTimeout(waiter.timer);
      waiter.resolve({
        ok: false,
        request_id: requestId,
        error: errorText,
        ...options,
      });
    }
    this.ackWaiters.clear();
  }
}
