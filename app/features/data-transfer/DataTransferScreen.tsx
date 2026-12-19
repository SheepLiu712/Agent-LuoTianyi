import { actionButtonStyles, actionButtonDisabled } from '../../shared/ui/actionButtonStyles';
import { SettingsHeader } from '../../shared/ui/SettingsHeader';
import React, { useCallback, useEffect, useRef, useState } from 'react';
import { ActivityIndicator, BackHandler, Modal, Pressable, ScrollView, StyleSheet, Text, View } from 'react-native';
import { useSafeAreaInsets } from 'react-native-safe-area-context';
import type { AppTheme } from '../../shared/ui/theme';
import { usePageNotices } from '../../shell/notices/AppNotices';
import type { AccountSession } from '../account/credentials';
import {
  commitImport, DataTransferError, downloadBackup, downloadExport, pickImportFile, previewImport, shareTransferFile,
  type ExportFormat, type ImportMode, type ImportPreview, type ImportResult,
  type TransferCounts, type TransferScope,
} from './dataTransferApi';

const SCOPE_LABELS: Record<TransferScope, string> = { all: '全部', chat: '聊天', memory: '记忆' };
const SCOPE_CONTENT: Record<TransferScope, string> = {
  all: '聊天及关联媒体、长期记忆、画像与聊天偏好',
  chat: '聊天及关联媒体',
  memory: '长期记忆、画像与聊天偏好',
};
const EXPORT_LABELS: Record<ExportFormat, string> = { zip: 'ZIP 恢复包', markdown: 'Markdown', txt: 'TXT' };

const OPERATION_LABELS = {
  export: '正在导出文件…', preview: '正在选择或预览文件…', commit: '正在导入并恢复聊天…',
  backup: '正在下载恢复备份…', refresh: '正在刷新并重连聊天…',
};
type Operation = keyof typeof OPERATION_LABELS;

interface Props {
  session: AccountSession;
  theme: AppTheme;
  onClose(): void;
  pauseChat(): boolean;
  resumeChat(refreshHistory: boolean): Promise<boolean>;
}

function Action({ label, onPress, disabled, theme, tone = 'neutral' }: {
  label: string;
  onPress(): void;
  disabled: boolean;
  theme: AppTheme;
  tone?: 'neutral' | 'primary' | 'danger';
}) {
  const button = actionButtonStyles(theme, tone === 'primary' ? 'primary' : 'secondary');
  return <Pressable accessibilityRole="button" accessibilityLabel={label} accessibilityState={{ disabled }}
    onPress={onPress} disabled={disabled}
    style={({ pressed }) => [button.container, tone === 'danger' && { backgroundColor: theme.dangerSurface },
      { opacity: pressed ? 0.8 : 1 }, disabled && actionButtonDisabled]}>
    <Text style={[button.text, tone === 'danger' && { color: theme.dangerText }]}>{label}</Text>
  </Pressable>;
}

function Choices<T extends string>({ label, labels, value, onChange, disabled, theme }: {
  label: string;
  labels: Record<T, string>;
  value: T;
  onChange(value: T): void;
  disabled: boolean;
  theme: AppTheme;
}) {
  return <View style={styles.group}>
    <Text style={[styles.label, { color: theme.text }]}>{label}</Text>
    <View accessibilityRole="radiogroup" accessibilityLabel={label} style={styles.choices}>
      {(Object.keys(labels) as T[]).map(option => {
        const selected = option === value;
        return <Pressable key={option} accessibilityRole="radio" accessibilityLabel={labels[option]}
          accessibilityState={{ checked: selected, disabled }} disabled={disabled}
          onPress={() => { if (!selected) onChange(option); }}
          style={({ pressed }) => [styles.option, {
            backgroundColor: selected ? theme.accentSoft : theme.surfaceAlt,
            borderColor: selected ? theme.accentText : theme.border,
            opacity: disabled ? 0.55 : pressed ? 0.75 : 1,
          }]}>
          <Text style={[styles.body, { color: theme.text, fontWeight: selected ? '700' : '400' }]}>
            {labels[option]}
          </Text>
        </Pressable>;
      })}
    </View>
  </View>;
}

function Card({ title, theme, children }: React.PropsWithChildren<{ title?: string; theme: AppTheme }>) {
  return <View style={[styles.card, { backgroundColor: theme.surface, borderColor: theme.border }]}>
    {title && <Text accessibilityRole="header" style={[styles.sectionTitle, { color: theme.text }]}>{title}</Text>}
    {children}
  </View>;
}

function Disclosure({ title, theme, children, inline = false }: React.PropsWithChildren<{ title: string; theme: AppTheme; inline?: boolean }>) {
  const [open, setOpen] = useState(false);
  const insets = useSafeAreaInsets();
  return <View>
    <Pressable accessibilityRole="button" accessibilityLabel={`${open && inline ? '收起' : '展开'}${title}`} accessibilityState={{ expanded: open }}
      onPress={() => setOpen(!open)}
      style={({ pressed }) => [styles.disclosureHeader, inline && styles.inlineDisclosureHeader, { opacity: pressed ? 0.75 : 1 }]}>
      <Text style={[styles.label, { color: theme.text }]}>{title}</Text>
      <Text style={[styles.body, { color: theme.textMuted }]}>{inline ? (open ? '▾' : '▸') : '›'}</Text>
    </Pressable>
    {open && inline && <View style={styles.group}>{children}</View>}
    {open && !inline && <Modal visible animationType="slide" onRequestClose={() => setOpen(false)}>
      <View style={[styles.secondary, { backgroundColor: theme.surface, paddingTop: insets.top }]}>
        <SettingsHeader title={title} theme={theme} onBack={() => setOpen(false)} />
        <ScrollView contentContainerStyle={[styles.content, { paddingBottom: Math.max(24, insets.bottom + 16) }]}>
          {children}
        </ScrollView>
      </View>
    </Modal>}
  </View>;
}

function countsText(counts: TransferCounts) {
  const media = counts.media === undefined ? '' : `，媒体 ${counts.media} 个`;
  return `聊天 ${counts.conversations} 条，长期记忆 ${counts.memories} 条${media}`;
}

export function DataTransferScreen({ session, theme, onClose, pauseChat, resumeChat }: Props) {
  const insets = useSafeAreaInsets();
  const showNotice = usePageNotices('data-transfer');
  const [tab, setTab] = useState<'export' | 'import'>('export');
  const [exportScope, setExportScope] = useState<TransferScope>('all');
  const [exportFormat, setExportFormat] = useState<ExportFormat>('zip');
  const [importScope, setImportScope] = useState<TransferScope>('all');
  const [preview, setPreview] = useState<{ fileName: string; data: ImportPreview }>();
  const [recovery, setRecovery] = useState<Pick<ImportPreview, 'preview_id' | 'scope'>>();
  const [result, setResult] = useState<ImportResult>();
  const [failureBackupId, setFailureBackupId] = useState<string>();
  const [operation, setOperation] = useState<Operation>();
  const [needsReconnect, setNeedsReconnect] = useState(false);
  const operationRef = useRef<Operation | 'confirm' | undefined>(undefined);
  const busy = operation !== undefined;
  const body = [styles.body, { color: theme.textSoft }];
  const imported = result?.imported ?? { conversations: 0, memories: 0, media: 0 };
  const skipped = result?.skipped ?? { conversations: 0, memories: 0, media: 0 };

  const goBack = useCallback(() => {
    if (!operationRef.current) onClose();
  }, [onClose]);

  useEffect(() => {
    const subscription = BackHandler.addEventListener('hardwareBackPress', () => { goBack(); return true; });
    return () => subscription.remove();
  }, [goBack]);

  async function run(kind: Operation, task: () => Promise<void>) {
    if (operationRef.current) return;
    operationRef.current = kind;
    setOperation(kind);
    try {
      await task();
    } catch (error) {
      if (error instanceof DataTransferError && error.pending) {
        setRecovery(error.pending);
        setResult(error.pending);
        setTab('import');
        return;
      }
      const message = error instanceof DataTransferError ? error.message : '操作未完成，请检查网络或文件权限后重试。';
      const uncertain = kind === 'commit' && (!(error instanceof DataTransferError) || !error.status || error.status >= 500);
      if (error instanceof DataTransferError && error.backupId) setFailureBackupId(error.backupId);
      const summary = message.split('\n')[0];
      showNotice({ theme, title: '操作未完成', position: 'center', blocking: true,
        message: uncertain ? `${summary}\n请先刷新聊天确认结果，再决定是否重新导入。` : summary,
        ...(summary !== message ? {
          cancel: { label: '关闭' },
          primary: { label: '查看详细信息', action: () => showNotice({
            theme, title: '错误详情', message, position: 'center', blocking: true,
          }) },
        } : {}),
      });
    } finally {
      operationRef.current = undefined;
      setOperation(undefined);
    }
  }

  async function reconnect(refreshHistory: boolean) {
    try {
      setNeedsReconnect(!(await resumeChat(refreshHistory)));
    } catch {
      setNeedsReconnect(true);
    }
  }

  async function withChatPaused<T>(task: () => Promise<T>, shouldRefresh: (value: T) => boolean = () => false, refreshOnError = false) {
    if (!pauseChat()) throw new DataTransferError('聊天有正在录制或发送的消息，请等待结束后再试。', 409);
    let refreshHistory = refreshOnError;
    try {
      const value = await task();
      refreshHistory = shouldRefresh(value);
      return value;
    } finally {
      await reconnect(refreshHistory);
    }
  }

  const indexPending = result?.committed === true && result.failed_phase === 'index';

  function exportData() {
    void run('export', async () => {
      const file = await withChatPaused(() => downloadExport(session, exportScope, exportFormat));
      await shareTransferFile(file);
    });
  }

  function chooseFile() {
    void run('preview', async () => {
      const file = await pickImportFile();
      if (!file) return;
      setPreview(undefined);
      const data = await previewImport(session, file, importScope);
      setPreview({ fileName: file.name, data });
    });
  }

  function submit(mode: ImportMode, confirmed: boolean) {
    const data = recovery ?? preview?.data;
    if (!data) return;
    void run('commit', async () => {
      const committed = await withChatPaused(
        () => commitImport(session, data.preview_id, mode, confirmed),
        value => value.committed && data.scope !== 'memory' && (recovery ? value.success : !indexPending),
        data.scope !== 'memory',
      );
      setResult(committed);
      if (committed.success) {
        setPreview(undefined);
        setRecovery(undefined);
      }
    });
  }

  function saveBackup(backupId: string) {
    void run('backup', async () => shareTransferFile(await downloadBackup(session, backupId)));
  }

  function confirmReplace() {
    if (!preview || operationRef.current) return;
    operationRef.current = 'confirm';
    showNotice({
      theme,
      title: '备份后替换？',
      message: `服务器会先生成恢复 ZIP，再替换当前账号的${SCOPE_CONTENT[preview.data.scope]}。完成后可下载备份。`,
      cancel: { label: '取消', action: () => { operationRef.current = undefined; } },
      primary: { label: '确认替换', action: () => { operationRef.current = undefined; submit('replace', true); } },
    });
  }

  return <View style={[styles.screen, { backgroundColor: theme.root, paddingTop: insets.top }]}
    accessibilityViewIsModal>
    <SettingsHeader title="聊天和记忆迁移" theme={theme} onBack={goBack} disabled={busy} />
    <ScrollView contentContainerStyle={[styles.content, { paddingBottom: Math.max(24, insets.bottom + 16) }]}
      style={styles.scroll}>
      {operation && <View style={[styles.progress, { backgroundColor: theme.surfaceAlt }]}>
        <ActivityIndicator color={theme.accentText} />
        <Text accessibilityLiveRegion="polite" style={[styles.body, styles.flexText, { color: theme.text }]}>
          {OPERATION_LABELS[operation]}
        </Text>
      </View>}
      {needsReconnect && <Card title="聊天连接待恢复" theme={theme}>
        <Text style={body} accessibilityLiveRegion="polite">可以手动刷新历史并重新连接。</Text>
        <Action label="刷新聊天并重连" disabled={busy} theme={theme} onPress={() => { void run('refresh', () => reconnect(true)); }} />
      </Card>}
      {failureBackupId && <Card title="可用的恢复备份" theme={theme}>
        <Action label="下载失败操作的恢复备份" disabled={busy} theme={theme} onPress={() => saveBackup(failureBackupId)} />
      </Card>}
      <Pressable accessibilityRole="button" accessibilityLabel="使用须知" onPress={() => showNotice({
        theme, title: '使用须知', position: 'center', blocking: true, dimmed: true,
        message: '1. 上传与下载上限 1 GiB，解压后上限 2 GiB、4096 项。\n\n2. 导入和导出时请暂停聊天，过程中服务器可能断开聊天连接。\n\n3. 请选择本软件导出的 ZIP 恢复包。',
      })} style={styles.usage}>
        <Text style={[styles.label, { color: theme.accentText }]}>使用须知</Text>
      </Pressable>
      <View accessibilityRole="tablist" style={[styles.tabs, { backgroundColor: theme.surfaceAlt }]}>
        {(['export', 'import'] as const).map(value => <Pressable key={value}
          accessibilityRole="tab" accessibilityLabel={value === 'export' ? '导出' : '导入'}
          accessibilityState={{ selected: tab === value, disabled: busy }} disabled={busy}
          onPress={() => setTab(value)}
          style={[styles.tab, { backgroundColor: tab === value ? theme.surface : 'transparent' }]}>
          <Text style={[styles.sectionTitle, { color: tab === value ? theme.accentText : theme.textMuted }]}>
            {value === 'export' ? '导出' : '导入'}
          </Text>
        </Pressable>)}
      </View>
      {tab === 'export' && <Card theme={theme}>
        <Text style={body}>导出 {SCOPE_LABELS[exportScope]} · {EXPORT_LABELS[exportFormat]}。</Text>
        <Action label="导出并打开系统分享" onPress={exportData} disabled={busy || indexPending} theme={theme} tone="primary" />
        <Disclosure title="导出高级设置" theme={theme} inline>
          <Choices label="导出范围" labels={SCOPE_LABELS} value={exportScope} onChange={setExportScope} disabled={busy} theme={theme} />
          <Choices label="保存格式" labels={EXPORT_LABELS} value={exportFormat} onChange={setExportFormat} disabled={busy} theme={theme} />
          <Text style={body}>{exportFormat === 'zip' ? 'ZIP 保留恢复所需的目录结构。' : '阅读副本仅供查看。需要还原时请选择 ZIP。'}</Text>
        </Disclosure>
      </Card>}
      {tab === 'import' && <Card theme={theme}>
        <Text style={body}>从 ZIP 恢复{SCOPE_LABELS[importScope]}。</Text>
        <Action label="选择文件并预览" onPress={chooseFile} disabled={busy || indexPending} theme={theme} tone="primary" />
        <Disclosure title="导入高级设置" theme={theme} inline>
          <Choices label="导入范围" labels={SCOPE_LABELS} value={importScope} disabled={busy || indexPending}
            onChange={value => { setImportScope(value); setPreview(undefined); }} theme={theme} />
        </Disclosure>
        {preview && !indexPending && <View style={[styles.preview, { backgroundColor: theme.surfaceAlt }]}>
          <Text accessibilityRole="header" style={[styles.label, { color: theme.text }]}>导入预览</Text>
          <Text style={body} accessibilityLiveRegion="polite">
            {`${preview.fileName}\n${SCOPE_LABELS[preview.data.scope]}\n${countsText(preview.data.counts)}`}
          </Text>
          {preview.data.warnings.map((warning, index) => <Text key={index} style={body}>• {warning}</Text>)}
          <Action label="合并去重" onPress={() => submit('merge', false)} disabled={busy} theme={theme} tone="primary" />
          <Action label="备份后替换" onPress={confirmReplace} disabled={busy} theme={theme} tone="danger" />
        </View>}
      </Card>}
      {tab === 'import' && result && <Card
        title={result.success ? '导入完成' : indexPending ? '数据已提交，索引恢复未完成' : '导入未完成'}
        theme={theme}>
        {!result.committed && <Text style={body} accessibilityLiveRegion="polite">数据尚未提交，请查看详细信息。</Text>}
        {indexPending && <Action label="继续恢复索引" disabled={busy} theme={theme}
          onPress={() => submit('merge', false)} tone="primary" />}
        {result.backup_id && <Action label="下载替换前的恢复备份" disabled={busy} theme={theme} onPress={() => {
          if (result.backup_id) saveBackup(result.backup_id);
        }} />}
        {Boolean(result.warnings?.length) && <Text style={body}>有提示，请查看详细信息。</Text>}
        <Disclosure title="详细信息" theme={theme}>
          {result.error && <Text style={body}>{result.error}</Text>}
          {result.rollback_error && <Text style={body}>恢复提示：{result.rollback_error}</Text>}
          <Text style={body}>{`导入 ${countsText(imported)}\n跳过 ${countsText(skipped)}`}</Text>
          {(result.warnings ?? []).map((warning, index) => <Text key={index} style={body}>• {warning}</Text>)}
        </Disclosure>
      </Card>}
    </ScrollView>
  </View>;
}

const styles = StyleSheet.create({
  screen: { ...StyleSheet.absoluteFillObject, zIndex: 110 },
  secondary: { flex: 1 },
  tabs: { flexDirection: 'row', padding: 4, borderRadius: 12 },
  tab: { flex: 1, minHeight: 48, alignItems: 'center', justifyContent: 'center', borderRadius: 8 },
  usage: { alignSelf: 'flex-end', minHeight: 48, justifyContent: 'center' },
  header: { flexDirection: 'row', alignItems: 'center', gap: 12, paddingHorizontal: 16, paddingVertical: 8, borderBottomWidth: 1 },
  pageTitle: { flex: 1, fontSize: 20, fontWeight: '700' },
  scroll: { flex: 1 },
  content: { width: '100%', maxWidth: 720, alignSelf: 'center', paddingHorizontal: 16, paddingTop: 16, gap: 16 },
  card: { borderWidth: 1, borderRadius: 12, padding: 16, gap: 12 },
  sectionTitle: { fontSize: 18, fontWeight: '700' },
  label: { fontSize: 15, fontWeight: '600' },
  body: { fontSize: 14, lineHeight: 20 },
  flexText: { flex: 1 },
  group: { gap: 8 },
  choices: { flexDirection: 'row', flexWrap: 'wrap', gap: 8 },
  option: { minHeight: 48, justifyContent: 'center', borderRadius: 8, borderWidth: 1, paddingHorizontal: 12, paddingVertical: 8 },
  buttonText: { fontSize: 15, fontWeight: '700', textAlign: 'center' },
  preview: { borderRadius: 8, padding: 12, gap: 12 },
  progress: { flexDirection: 'row', alignItems: 'center', gap: 8, padding: 12, borderRadius: 8 },
  inlineDisclosureHeader: { paddingHorizontal: 0 },
  disclosureHeader: { flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between', minHeight: 48, borderRadius: 8, paddingHorizontal: 12, paddingVertical: 8 },
});
