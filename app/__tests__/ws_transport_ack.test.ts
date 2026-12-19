import { normalizeServerAck } from '../features/chat/connection/ws_ack';
import { WebSocketTransport } from '../features/chat/connection/ws_transport';

jest.mock('react-native', () => ({
  AppState: {
    currentState: 'active',
    addEventListener: jest.fn(() => ({ remove: jest.fn() })),
  },
}));
jest.mock('../config', () => ({
  server_config: { BASE_URL: 'http://localhost:60030' },
}));

describe('normalizeServerAck', () => {
  it('keeps legacy ACK payloads compatible', () => {
    expect(normalizeServerAck({ received_event_type: 'user_text' }, 'msg-1')).toEqual({
      ok: true,
      request_id: 'msg-1',
    });
  });

  it('marks overload NACKs as retryable', () => {
    expect(
      normalizeServerAck(
        { ok: false, code: 'OVERLOADED', message: 'ingress queue is full', retryable: true },
        'msg-2',
      ),
    ).toEqual({
      ok: false,
      request_id: 'msg-2',
      error: '[OVERLOADED] ingress queue is full',
      code: 'OVERLOADED',
      retryable: true,
      drop: false,
    });
  });

  it('marks permanent rejection as terminal', () => {
    expect(normalizeServerAck({ ok: false, code: 'BAD_MESSAGE' }, 'msg-3')).toMatchObject({
      ok: false,
      drop: true,
      retryable: false,
    });
  });
});

describe('WebSocketTransport readiness failures', () => {
  function transport() {
    return new WebSocketTransport('alice', 'token', {
      onAgentMessage: jest.fn(),
      onAgentStateChanged: jest.fn(),
      onError: jest.fn(),
    }, { expectedCharacterId: 'luotianyi' });
  }

  it('keeps the same id retryable while temporarily not ready', async () => {
    const ws = transport();
    (ws as any).waitUntilChatReady = jest.fn().mockResolvedValue('timeout');

    await expect(ws.submitUserText('hello', false, 10, 'msg-not-ready')).resolves.toMatchObject({
      ok: false,
      request_id: 'msg-not-ready',
      retryable: true,
      drop: false,
    });
  });

  it('drops only an explicit authentication rejection', async () => {
    const ws = transport();
    (ws as any).waitUntilChatReady = jest.fn().mockResolvedValue('auth_rejected');

    await expect(ws.submitUserText('hello', false, 10, 'msg-auth')).resolves.toMatchObject({
      ok: false,
      request_id: 'msg-auth',
      code: 'AUTH_REJECTED',
      retryable: false,
      drop: true,
    });
  });

  it('advertises negative ACK support in the auth payload', () => {
    const ws = transport();
    const send = jest.fn();
    const originalWebSocket = globalThis.WebSocket;
    Object.defineProperty(globalThis, 'WebSocket', {
      configurable: true,
      value: { OPEN: 1 },
    });

    try {
      (ws as any).ws = { readyState: 1, send };
      (ws as any).sendAuth();

      const envelope = JSON.parse(send.mock.calls[0][0]);
      expect(envelope.payload.capabilities).toEqual(['negative_ack_v1', 'chat_playback_v1']);
    } finally {
      Object.defineProperty(globalThis, 'WebSocket', {
        configurable: true,
        value: originalWebSocket,
      });
    }
  });

  it('sends a single playback receipt only for negotiated, requested finals on the receiving socket', () => {
    const ws = transport();
    const send = jest.fn();
    const onAgentMessage = jest.fn();
    Object.assign(ws, { isStopped: false, socketEpoch: 1, sendRaw: send, callbacks: { onAgentMessage } });
    const receive = (type: string, payload: object) => (ws as any).handleServerMessage(JSON.stringify({ type, payload }));
    const final = { uuid: 'reply', is_final_package: true, playback_required: true };
    receive('auth_ok', { capabilities: ['negative_ack_v1'] });
    receive('agent_message', final);
    receive('auth_ok', { capabilities: ['chat_playback_v1'] });
    receive('agent_message', { ...final, is_final_package: false });
    receive('agent_message', { ...final, playback_required: false });
    expect(onAgentMessage.mock.calls.every(([, receipt]) => !receipt)).toBe(true);
    receive('agent_message', final);
    const complete = onAgentMessage.mock.calls[3][1];
    complete('completed');
    complete('stopped');
    expect(send.mock.calls).toEqual([[{ type: 'playback.completed', payload: { message_id: 'reply' } }]]);
    receive('agent_message', { ...final, uuid: 'late' });
    Object.assign(ws, { socketEpoch: 2 });
    receive('auth_ok', { capabilities: ['chat_playback_v1'] });
    onAgentMessage.mock.calls[4][1]('completed');
    expect(send).toHaveBeenCalledTimes(1);
  });

  it('suppresses reconnect after AUTH_ERROR and resets backoff only on AUTH_OK', () => {
    const ws = transport();
    const close = jest.fn();
    Object.assign(ws as any, { isStopped: false, socketEpoch: 1, ws: { close } });
    (ws as any).reconnectAttempts = 5;

    (ws as any).handleServerMessage(JSON.stringify({
      type: 'auth_error',
      payload: { code: 'INVALID_TOKEN', message: 'invalid token' },
    }), 1);

    expect((ws as any).authRejected).toBe(true);
    expect((ws as any).canReconnectAfterClose()).toBe(false);
    expect((ws as any).reconnectAttempts).toBe(5);
    expect(close).toHaveBeenCalledTimes(1);

    (ws as any).handleServerMessage(JSON.stringify({ type: 'auth_ok', payload: {} }), 1);
    expect((ws as any).authRejected).toBe(false);
    expect((ws as any).canReconnectAfterClose()).toBe(true);
    expect((ws as any).reconnectAttempts).toBe(0);
  });

  it('sends an error response when the LLM handler throws', async () => {
    const send = jest.fn();
    const ws = transport();
    (ws as any).ws = { readyState: 1, send };
    (ws as any).callbacks.onLlmRequest = jest.fn().mockRejectedValue(new Error('SecureStore failed'));

    await (ws as any).handleLlmRequest({ request_id: 'llm-1' });

    expect(JSON.parse(send.mock.calls[0][0])).toMatchObject({
      type: 'llm_response',
      payload: {
        request_id: 'llm-1',
        error: 'Error: SecureStore failed',
      },
    });
  });
});

describe('voice operation deadline', () => {
  function readyTransport() {
    const ws = new WebSocketTransport('alice', 'token', { onAgentMessage: jest.fn(), onAgentStateChanged: jest.fn(), onError: jest.fn() }, { expectedCharacterId: 'luotianyi' });
    Object.assign(ws, { isStopped: false, isConnected: true, isAuthed: true, isChatReady: true });
    const send = jest.fn().mockReturnValue(true);
    (ws as any).sendRaw = send;
    return { ws, send };
  }
  beforeEach(() => jest.useFakeTimers());
  afterEach(() => jest.useRealTimers());

  it('connection readiness and ACK share one budget, and late ACK cannot settle an expired waiter', async () => {
    const { ws, send } = readyTransport();
    Object.assign(ws, { isConnected: false, isAuthed: false, isChatReady: false });
    const result = ws.submitVoicePhase({ phase: 'chunk', upload_id: 'v' }, 1000, 'v:chunk:0');
    await jest.advanceTimersByTimeAsync(800);
    Object.assign(ws, { isConnected: true, isAuthed: true, isChatReady: true });
    await jest.advanceTimersByTimeAsync(80);
    expect(send).toHaveBeenCalledTimes(1);
    await jest.advanceTimersByTimeAsync(120);
    await expect(result).resolves.toMatchObject({ ok: false, request_id: 'v:chunk:0' });
    expect((ws as any).ackWaiters.size).toBe(0);
    (ws as any).handleServerMessage(JSON.stringify({ type: 'server_ack', reply_to: 'v:chunk:0', payload: { ok: true } }));
    await expect(result).resolves.toMatchObject({ ok: false });
  });

  it('never sends expired voice operations after reconnection', async () => {
    const { ws, send } = readyTransport();
    Object.assign(ws, { isConnected: false, isAuthed: false, isChatReady: false });
    const result = ws.submitVoicePhase({ phase: 'begin', upload_id: 'v' }, 125, 'v:begin');
    await jest.advanceTimersByTimeAsync(125);
    await expect(result).resolves.toMatchObject({ ok: false });
    Object.assign(ws, { isConnected: true, isAuthed: true, isChatReady: true });
    await jest.advanceTimersByTimeAsync(10000);
    expect(send).not.toHaveBeenCalled();
  });

  it('does not defer abort until a later connection where the same upload may be retried', async () => {
    const { ws, send } = readyTransport();
    Object.assign(ws, { isConnected: false, isAuthed: false, isChatReady: false });
    await expect(ws.submitVoicePhase({ phase: 'abort', upload_id: 'v' }, 1000, 'v:abort')).resolves.toMatchObject({ ok: false });
    Object.assign(ws, { isConnected: true, isAuthed: true, isChatReady: true });
    await jest.advanceTimersByTimeAsync(10000);
    expect(send).not.toHaveBeenCalled();
  });
});
