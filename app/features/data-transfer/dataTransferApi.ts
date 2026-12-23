import * as DocumentPicker from 'expo-document-picker';
import * as FileSystem from 'expo-file-system/legacy';
import * as Sharing from 'expo-sharing';
import type { AccountSession } from '../account/credentials';

export type TransferScope = 'all' | 'chat' | 'memory';
export type ExportFormat = 'zip' | 'markdown' | 'txt';
export type ImportMode = 'merge' | 'replace';

export interface TransferCounts {
  conversations: number;
  memories: number;
  media?: number;
}

export interface ImportPreview {
  preview_id: string;
  scope: TransferScope;
  counts: TransferCounts;
  warnings: string[];
}

export interface ImportResult {
  success: boolean;
  committed: boolean;
  failed_phase: 'commit' | 'index' | null;
  imported?: TransferCounts;
  skipped?: TransferCounts;
  backup_id?: string | null;
  warnings?: string[];
  error?: string;
  rollback_error?: string | null;
}

type PendingRestore = ImportResult & Pick<ImportPreview, 'preview_id' | 'scope'>;

const MAX_IMPORT_BYTES = 1024 * 1024 * 1024;
const EXPORT_FILES: Record<ExportFormat, { extension: string; mimeType: string }> = {
  zip: { extension: 'zip', mimeType: 'application/zip' },
  markdown: { extension: 'md', mimeType: 'text/markdown' },
  txt: { extension: 'txt', mimeType: 'text/plain' },
};

export class DataTransferError extends Error {
  constructor(
    message: string, readonly status?: number, readonly backupId?: string, readonly pending?: PendingRestore,
  ) {
    super(message);
  }
}

function httpError(status: number, detail?: unknown) {
  const messages: Record<number, string> = {
    400: '请求或数据文件无效，请检查所选文件和格式。',
    401: '登录已失效，请重新登录后再试。',
    403: '当前账号无权访问这份数据。',
    404: '预览或备份不存在。请重新预览文件，或确认备份仍可用。',
    409: '当前操作冲突。请等通话或数据操作结束后再试，预览失效时请重新预览。',
    410: '预览已过期，请重新选择文件。',
    413: '文件超过服务端限制，上传上限为 1 GiB。',
    422: '文件内容或选项无法验证，请确认文件格式和导入范围。',
  };
  const problem = typeof detail === 'object' && detail !== null ? detail as Record<string, unknown> : undefined;
  const explanation = typeof detail === 'string' ? detail : problem?.code;
  const backupId = typeof problem?.backup_id === 'string' ? problem.backup_id : undefined;
  const scope = problem?.scope;
  if (status === 409 && problem?.code === 'USER_DATA_TRANSFER_RESTORE_PENDING'
      && typeof problem.preview_id === 'string' && problem.preview_id
      && (scope === 'all' || scope === 'chat' || scope === 'memory')) {
    return new DataTransferError('数据已提交，索引恢复未完成。', status, backupId, {
      preview_id: problem.preview_id, scope, success: false, committed: true, failed_phase: 'index',
      backup_id: backupId,
    });
  }
  const message = messages[status] ?? `服务器请求失败（HTTP ${status}）。`;
  return new DataTransferError(
    status < 500 && typeof explanation === 'string' ? `${message}\n${explanation.slice(0, 500)}` : message,
    status,
    backupId,
  );
}

function parseResponse<T>(text: string, status: number): T {
  let data: unknown;
  try {
    data = JSON.parse(text);
  } catch {
    if (status < 200 || status >= 300) throw httpError(status);
    throw new DataTransferError('服务器未返回有效的数据结果。');
  }
  if (status < 200 || status >= 300) {
    throw httpError(status, (data as { detail?: unknown } | null)?.detail);
  }
  if (!data || typeof data !== 'object' || Array.isArray(data)) {
    throw new DataTransferError('服务器未返回有效的数据结果。');
  }
  return data as T;
}

function validCounts(counts: TransferCounts | null | undefined): boolean {
  return Boolean(counts && Number.isInteger(counts.conversations) && Number.isInteger(counts.memories)
    && (counts.media === undefined || Number.isInteger(counts.media)));
}

function validWarnings(warnings: unknown): boolean {
  return Array.isArray(warnings) && warnings.every(warning => typeof warning === 'string');
}

function transferUrl(session: AccountSession, path: string) {
  return `${session.serverUrl.replace(/\/+$/, '')}/user/data${path}`;
}

function bearer(session: AccountSession) {
  return { Authorization: `Bearer ${session.token}` };
}

export async function pickImportFile() {
  const result = await DocumentPicker.getDocumentAsync({
    type: ['application/zip', 'application/x-zip-compressed', 'application/octet-stream'],
    copyToCacheDirectory: true,
    multiple: false,
    base64: false,
  });
  return result.canceled ? null : result.assets[0] ?? null;
}

export async function previewImport(
  session: AccountSession,
  file: DocumentPicker.DocumentPickerAsset,
  scope: TransferScope,
): Promise<ImportPreview> {
  const isCacheCopy = FileSystem.cacheDirectory && file.uri.startsWith(FileSystem.cacheDirectory);
  try {
    if (file.size !== undefined && file.size > MAX_IMPORT_BYTES) throw httpError(413);
    if (!file.uri.startsWith('file://')) {
      throw new DataTransferError('无法读取所选文件。请先将文件保存到设备，再重新选择。');
    }
    const info = await FileSystem.getInfoAsync(file.uri);
    if (!info.exists || info.isDirectory) throw new DataTransferError('所选文件不可读取，请重新选择。');
    if (info.size > MAX_IMPORT_BYTES) throw httpError(413);

    const query = new URLSearchParams({ scope });
    const response = await FileSystem.uploadAsync(transferUrl(session, `/import/preview?${query}`), file.uri, {
      httpMethod: 'POST',
      uploadType: FileSystem.FileSystemUploadType.BINARY_CONTENT,
      headers: { ...bearer(session), 'Content-Type': 'application/octet-stream' },
    });
    const preview = parseResponse<ImportPreview>(response.body, response.status);
    if (typeof preview.preview_id !== 'string' || !preview.preview_id || !validCounts(preview.counts)
      || !validWarnings(preview.warnings)
      || !(preview.scope === 'chat' || preview.scope === 'memory' || preview.scope === 'all')) {
      throw new DataTransferError('服务器未返回有效的文件预览。');
    }
    return preview;
  } finally {
    if (isCacheCopy) await FileSystem.deleteAsync(file.uri, { idempotent: true }).catch(() => undefined);
  }
}

export async function commitImport(
  session: AccountSession,
  previewId: string,
  mode: ImportMode,
  confirmReplace: boolean,
): Promise<ImportResult> {
  if (mode === 'replace' && !confirmReplace) throw new DataTransferError('请先确认本次替换操作。');
  const response = await fetch(transferUrl(session, '/import/commit'), {
    method: 'POST',
    headers: { ...bearer(session), 'Content-Type': 'application/json' },
    body: JSON.stringify({
      preview_id: previewId,
      mode,
      confirm_replace: mode === 'replace' && confirmReplace,
    }),
  });
  const result = parseResponse<ImportResult>(await response.text(), response.status);
  const validCommitted = result.committed === true
    && ((result.success === true && result.failed_phase === null)
      || (result.success === false && result.failed_phase === 'index'))
    && validCounts(result.imported) && validCounts(result.skipped) && validWarnings(result.warnings);
  const validFailed = result.success === false && result.committed === false && result.failed_phase === 'commit';
  if (!validCommitted && !validFailed) {
    throw new DataTransferError('服务器未返回完整的导入结果。');
  }
  return result;
}

interface TransferFile {
  uri: string;
  mimeType: string;
}

const archiveErrors = new Map<string, string>([
  ['TRANSFER_DATA_JSON_TOO_LARGE', '聊天和记忆数据文件 data.json 超过 256 MiB。请联系管理员协助迁移。'],
  ['Archive member exceeds the size limit', '备份中有文件超过服务器限制。旧版服务器限制每个文件为 64 MiB，请联系管理员检查版本。'],
  ['Archive exceeds the upload size limit', '压缩包超过 1 GiB，请缩小导出范围。'],
  ['Archive exceeds the expanded size limit', '解压后的数据超过 2 GiB，请缩小导出范围。'],
  ['Archive contains too many entries', '备份文件和目录超过 4096 项，请缩小导出范围。'],
  ['TRANSFER_MEDIA_TOTAL_TOO_LARGE', '媒体文件总量超过服务器限制，请联系管理员协助迁移。'],
  ['Invalid media file or size', '媒体文件无效或单个文件超过 64 MiB。'],
  ['TRANSFER_MEDIA_REFERENCE_CONFLICT', '媒体引用冲突，请联系管理员检查媒体记录。'],
]);

async function downloadBadRequest(uri: string) {
  const info = await FileSystem.getInfoAsync(uri).catch(() => undefined);
  let message: string | undefined;
  if (info?.exists && !info.isDirectory && info.size <= 64 * 1024) {
    const body = await FileSystem.readAsStringAsync(uri).catch(() => '');
    try {
      const detail = JSON.parse(body)?.detail;
      message = archiveErrors.get(typeof detail === 'string' ? detail : detail?.code);
    } catch {
      // 代理可能返回 HTML，不能把响应正文显示给用户。
    }
  }
  return new DataTransferError(message ?? '服务器无法提供备份，请联系管理员检查数据（HTTP 400）。', 400);
}

async function downloadFile(session: AccountSession, path: string, name: string, format: ExportFormat): Promise<TransferFile> {
  if (!FileSystem.cacheDirectory) throw new DataTransferError('应用缓存不可用，无法下载文件。');
  const directory = `${FileSystem.cacheDirectory}data-transfer/`;
  await FileSystem.makeDirectoryAsync(directory, { intermediates: true });
  const stamp = new Date().toISOString().replace(/[:.]/g, '-');
  const { extension, mimeType } = EXPORT_FILES[format];
  const uri = `${directory}${name}-${stamp}.${extension}`;
  let downloadedUri = uri;
  try {
    const task = FileSystem.createDownloadResumable(transferUrl(session, path), uri, { headers: bearer(session) });
    const response = await task.downloadAsync();
    if (!response) throw new DataTransferError('文件下载未完成，请重试。');
    downloadedUri = response.uri ?? uri;
    if (response.status === 400) throw await downloadBadRequest(downloadedUri);
    if (response.status === 409) {
      const body = await FileSystem.readAsStringAsync(downloadedUri).catch(() => '');
      parseResponse<never>(body, response.status);
    }
    if (response.status !== 200) throw httpError(response.status);
    return { uri: response.uri, mimeType };
  } catch (error) {
    await FileSystem.deleteAsync(downloadedUri, { idempotent: true }).catch(() => undefined);
    throw error;
  }
}

export function downloadExport(session: AccountSession, scope: TransferScope, format: ExportFormat) {
  const query = new URLSearchParams({ scope, format });
  return downloadFile(session, `/export?${query}`, `agentluo-${scope}`, format);
}

export function downloadBackup(session: AccountSession, backupId: string) {
  return downloadFile(session, `/backups/${encodeURIComponent(backupId)}`, 'agentluo-backup', 'zip');
}

export async function shareTransferFile(file: TransferFile) {
  if (!(await Sharing.isAvailableAsync())) throw new DataTransferError('此设备无法打开系统分享。');
  // 系统分享返回后，接收应用仍可能读取此文件，因此由系统回收应用缓存。
  await Sharing.shareAsync(file.uri, { dialogTitle: '保存或分享文件', mimeType: file.mimeType });
}
