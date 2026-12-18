import * as FileSystem from 'expo-file-system/legacy';
import { AgentMessagePayload } from '../../../types/chat';
import { addDebugTrace } from '../../../utils/debug_trace';
import { compressImageForUpload, MAX_IMAGE_FILE_SIZE_BYTES } from '../image_compression';
import { WebSocketTransport, type PlaybackReceipt } from './ws_transport';

interface SendResult {
  ok: boolean;
  request_id: string;
  error?: string;
  drop?: boolean;
  message_uuid?: string;
  duration_ms?: number;
}

export interface ConnectCallbacks {
  onChatReady?: (payload: {characterId:string;interactionId:string}) => void;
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
}

function sanitizeBase64(input: string) {
  const idx = input.indexOf(',');
  return idx >= 0 ? input.slice(idx + 1) : input;
}

export class NetworkClient {
  private transport: WebSocketTransport | null = null;

  connectWs(username: string, token: string, expectedCharacterId: string, callbacks: ConnectCallbacks) {
    this.disconnectWs();
    addDebugTrace('network', 'connectWs', { username });
    this.transport = new WebSocketTransport(username, token, callbacks, { expectedCharacterId });
    this.transport.start();
  }

  disconnectWs() {
    if (this.transport) {
      addDebugTrace('network', 'disconnectWs');
      this.transport.stop();
      this.transport = null;
    }
  }

  async reconnectWs(
    username: string,
    token: string,
    expectedCharacterId: string,
    callbacks: ConnectCallbacks,
    ownershipRetryBudgetMs = 10_000,
  ): Promise<boolean> {
    this.disconnectWs();
    const transport = new WebSocketTransport(username, token, callbacks, {
      expectedCharacterId,
      ownershipRetryBudgetMs,
    });
    this.transport = transport;
    transport.start();
    const ready = await transport.waitForChatReady(ownershipRetryBudgetMs);
    if (!ready && this.transport === transport) {
      transport.stop();
      this.transport = null;
    }
    return ready && this.transport === transport;
  }

  async prepareCallSwitch(clientRequestId: string, characterId: string): Promise<void> {
    if (!this.transport) throw new Error('CHAT_TRANSPORT_UNAVAILABLE');
    await this.transport.prepareCallSwitch(clientRequestId, characterId);
    this.disconnectWs();
  }

  sendChat(text: string, isProactive = false, clientMsgId?: string): Promise<SendResult> {
    if (!this.transport) {
      addDebugTrace('network', 'sendChat blocked: no transport');
      return Promise.resolve({
        ok: false,
        request_id: clientMsgId || `local-${Date.now()}`,
        error: 'not logged in',
        drop: true,
      });
    }
    addDebugTrace('network', 'sendChat', { textLength: text.length });
    return this.transport.submitUserText(text, isProactive, 10000, clientMsgId);
  }

  async sendImage(imageUri: string, mimeType: string, clientMsgId?: string): Promise<SendResult> {
    if (!this.transport) {
      addDebugTrace('network', 'sendImage blocked: no transport');
      return {
        ok: false,
        request_id: clientMsgId || `local-${Date.now()}`,
        error: 'not logged in',
        drop: true,
      };
    }

    try {
      let uploadUri = imageUri;
      let uploadMimeType = mimeType;
      let originalSize: number | undefined;
      try {
        const imageInfo = await FileSystem.getInfoAsync(imageUri);
        originalSize = imageInfo.exists && typeof imageInfo.size === 'number' ? imageInfo.size : undefined;
      } catch {
        // Metadata can be unavailable even when the URI remains readable.
        addDebugTrace('network', 'sendImage file size unavailable', { imageUri });
      }

      {
        addDebugTrace('network', 'sendImage compression started', { imageUri, mimeType, originalSize });
        const compressedImage = await compressImageForUpload(imageUri, mimeType);
        if (!compressedImage.ok || compressedImage.size === undefined || compressedImage.size > MAX_IMAGE_FILE_SIZE_BYTES) {
          addDebugTrace('network', 'sendImage compression failed', {
            imageUri,
            originalSize,
            reason: compressedImage.ok ? 'compressed size unavailable or over limit' : compressedImage.reason,
          });
          return {
            ok: false,
            request_id: clientMsgId || `local-${Date.now()}`,
            error: compressedImage.ok || compressedImage.reason === 'compressed image remains too large'
              ? '图片过大（上限约 6 MB），请选择更小的图片'
              : '无法处理图片，请转换为普通 JPEG 或 PNG 后重试',
            drop: true,
          };
        }
        uploadUri = compressedImage.uri;
        uploadMimeType = compressedImage.mimeType;
        addDebugTrace('network', 'sendImage compression completed', {
          originalSize,
          compressedSize: compressedImage.size,
          uploadUri,
          uploadMimeType,
        });
      }

      addDebugTrace('network', 'sendImage read file', {
        imageUri: uploadUri,
        mimeType: uploadMimeType,
        originalSize,
      });
      const imageBase64 = await FileSystem.readAsStringAsync(uploadUri, {
        encoding: FileSystem.EncodingType.Base64,
      });

      return this.transport.submitUserImage(
        sanitizeBase64(imageBase64),
        uploadMimeType,
        uploadUri,
        10000,
        clientMsgId,
      );
    } catch {
      addDebugTrace('network', 'sendImage failed: read file error', { imageUri });
      return {
        ok: false,
        request_id: clientMsgId || `local-${Date.now()}`,
        error: 'failed to read image file',
        drop: true,
      };
    }
  }

  sendTouch(
    touchArea: string | string[],
    clickFrequency?: Record<string, number>,
    touchMeta?: Record<string, unknown>,
    clientMsgId?: string,
  ): Promise<SendResult> {
    if (!this.transport) {
      addDebugTrace('network', 'sendTouch blocked: no transport');
      return Promise.resolve({
        ok: false,
        request_id: clientMsgId || `local-${Date.now()}`,
        error: 'not logged in',
        drop: true,
      });
    }
    addDebugTrace('network', 'sendTouch', { touchArea });
    return this.transport.submitUserTouch(touchArea, clickFrequency, touchMeta, 10000, clientMsgId);
  }

  sendTypingEvent(textLength: number, clientMsgId?: string): Promise<SendResult> {
    if (!this.transport) {
      addDebugTrace('network', 'sendTyping blocked: no transport');
      return Promise.resolve({
        ok: false,
        request_id: clientMsgId || `local-${Date.now()}`,
        error: 'not logged in',
        drop: true,
      });
    }
    addDebugTrace('network', 'sendTyping', { textLength });
    return this.transport.submitUserTyping(textLength, 10000, clientMsgId);
  }

  sendImageSelecting(clientMsgId?: string): Promise<SendResult> {
    if (!this.transport) {
      addDebugTrace('network', 'sendImageSelecting blocked: no transport');
      return Promise.resolve({
        ok: false,
        request_id: clientMsgId || `local-${Date.now()}`,
        error: 'not logged in',
        drop: true,
      });
    }
    addDebugTrace('network', 'sendImageSelecting');
    return this.transport.submitUserImageSelecting(5000, clientMsgId);
  }

  sendImageSelectingCancel(clientMsgId?: string): Promise<SendResult> {
    if (!this.transport) {
      addDebugTrace('network', 'sendImageSelectingCancel blocked: no transport');
      return Promise.resolve({
        ok: false,
        request_id: clientMsgId || `local-${Date.now()}`,
        error: 'not logged in',
        drop: true,
      });
    }
    addDebugTrace('network', 'sendImageSelectingCancel');
    return this.transport.submitUserImageSelectingCancel(5000, clientMsgId);
  }

  sendVoiceRecordingStarted(recordingId: string, clientMsgId?: string) {
    if (!this.transport) return Promise.resolve({ ok: false, request_id: clientMsgId || `local-${Date.now()}`, error: 'not logged in', drop: true });
    return this.transport.submitVoiceRecordingStarted(recordingId, 5000, clientMsgId);
  }

  sendVoiceRecordingCancelled(recordingId: string, clientMsgId?: string) {
    if (!this.transport) return Promise.resolve({ ok: false, request_id: clientMsgId || `local-${Date.now()}`, error: 'not logged in', drop: true });
    return this.transport.submitVoiceRecordingCancelled(recordingId, 5000, clientMsgId);
  }

  sendVoicePhase(payload: Record<string, unknown>, clientMsgId?: string, budgetMs = 5000) {
    if (!this.transport) return Promise.resolve({ ok: false, request_id: clientMsgId || `local-${Date.now()}`, error: 'not logged in', drop: true });
    return this.transport.submitVoicePhase(payload, budgetMs, clientMsgId);
  }


}
