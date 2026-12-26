import { InterfaceEditor, type InterfaceKind, type ServerModelKind } from './model-interfaces';
import React, { useEffect, useMemo, useState } from 'react';
import { createRoot } from 'react-dom/client';
import './styles.css';

type DashboardSummary = {
  window_days: number;
  llm: Record<string, number>;
  pipeline: Record<string, LatencySummary>;
  logs: Record<string, number>;
  recent_logs: LogEvent[];
};

type LatencySummary = {
  count: number;
  avg_ms: number;
  p50_ms: number;
  p90_ms: number;
  p99_ms: number;
  max_ms: number;
};

type ProviderSummary = {
  kind: string; model: string; attempts: number; succeeded: number; cancelled: number; unfinished: number;
  network_errors: number; http_errors: number; response_errors: number; missing_usage: number;
  input_tokens: number | null; output_tokens: number | null; cached_tokens: number | null; total_tokens: number | null;
};
type ProviderRequest = {
  attempt_id: string; started_at: string; model: string; module: string | null; kind: string;
  status: string; http_status: number | null; error_type: string | null; request_id: string | null;
  response_id: string | null; total_tokens: number | null;
};
type RerankRow = {
  attempt_id: string; started_at: string; request_id: string | null; model: string; status: string; input_tokens: number | null;
  batches: number; vector: number; keyword: number; fused: number; direct: number; candidates: number;
  inherited: number; recent_excluded: number; grouped: number; duplicates: number; documents: number;
  topic_chars: number; history_chars: number; profile_chars: number; query_chars: number; document_chars: number;
  selected: number | null; materials: number | null; selection_units: number | null; prompt_chars: number | null;
  original_ranks: (number | null)[] | null;
};
type RerankSummary = {
  attempts: number; completed: number; documents: number; duplicates: number; reported: number;
  input_tokens: number | null; avg_selected: number | null; avg_prompt_chars: number | null; recent: RerankRow[];
};
type LlmSummary = {
  rerank?: RerankSummary;
  provider_requests?: ProviderSummary[];
  recent_provider_requests?: ProviderRequest[];
  window_type: 'days' | 'recent';
  window_days?: number;
  recent_limit?: number;
  totals: Record<string, number>;
  by_module: Array<Record<string, string | number | null>>;
  time_buckets: Array<Record<string, string | number>>;
  daily: Array<Record<string, string | number>>;
};

type AdminAuthStatus = {
  configured: boolean;
  setup_required: boolean;
};

type RuntimeStatus = {
  state: string;
  running: boolean;
  busy?: boolean;
  last_error?: string | null;
  last_started_at?: string | null;
  last_stopped_at?: string | null;
  validation?: RuntimeValidation | null;
};

type RuntimeValidation = {
  ok: boolean;
  core_ok: boolean;
  items: ValidationItem[];
  world_disabled: ValidationItem[];
};

type ValidationItem = {
  scope: string;
  name: string;
  status: string;
  severity: string;
  message: string;
};

type SecretInfo = {
  configured: boolean;
  source?: string | null;
  masked: string;
  required?: boolean;
  referenced?: boolean;
  category?: 'required' | 'llm_api_key' | 'custom' | string;
};

type SecretStatus = Record<string, SecretInfo>;

type QQMusicCredentialStatus = {
  state: 'idle' | 'running' | 'success' | 'failed';
  running: boolean;
  message: string;
  started_at?: string | null;
  finished_at?: string | null;
  success?: boolean | null;
  credential_file?: string | null;
  legacy_file?: string | null;
  qr_file?: string | null;
};

type LlmInterfaceConfig = {
  api_type?: string;
  model?: string;
  api_key?: string;
  base_url?: string;
  can_enable_thinking?: boolean;
  can_use_json?: boolean;
  default_params?: Record<string, unknown>;
  [key: string]: unknown;
};

type ModelKind = 'llm' | 'vlm' | 'audio';

type ModuleBinding = {
  path: string;
  kind: ModelKind | ServerModelKind;
  interface_name: string;
  prompt_name?: string;
  enable_thinking?: boolean;
  use_json?: boolean;
  client_model_type?: string;
  params?: Record<string, unknown>;
  params_text?: string;
};

type ClientModelType = {
  id: string;
  name: string;
  description: string;
  model_kind: ModelKind;
  requires_json: boolean;
  requires_thinking: boolean;
};

type ComponentStartup = {
  speaking_enabled: boolean;
};

function componentStartupValues(values?: Partial<ComponentStartup>): ComponentStartup {
  return { speaking_enabled: values?.speaking_enabled ?? true };
}

type LlmConfigInfo = {
  available_llms: Record<string, LlmInterfaceConfig>;
  available_vlms: Record<string, LlmInterfaceConfig>;
  available_audio_models: Record<string, LlmInterfaceConfig>;
  available_embeddings: Record<string, LlmInterfaceConfig>;
  available_rerankers: Record<string, LlmInterfaceConfig>;
  available_decision_models: Record<string, LlmInterfaceConfig>;
  call_transport: { enabled?: boolean; realtime_speech?: Record<string, unknown>; [key: string]: unknown };
  call_setup_timeout: number | string;
  client_model_types: ClientModelType[];
  client_interfaces_enabled: boolean;
  module_bindings: ModuleBinding[];
  component_startup: ComponentStartup;
};

type LlmConfigPatch = Omit<Partial<LlmConfigInfo>, 'component_startup'> & {
  component_startup?: Partial<ComponentStartup>;
};

const modelPanels = [
  {
    title: '模型 Interface（供应商接口）',
    Editor: LlmInterfacesDraftEditor,
    select: ({ available_llms, available_vlms, available_audio_models, available_embeddings, available_rerankers, available_decision_models }: LlmConfigInfo) =>
      ({ available_llms, available_vlms, available_audio_models, available_embeddings, available_rerankers, available_decision_models }),
  },
  {
    title: '用户自填写 Interface',
    Editor: ClientModelTypesDraftEditor,
    select: ({ client_model_types, client_interfaces_enabled }: LlmConfigInfo) => ({ client_model_types, client_interfaces_enabled }),
  },
  {
    title: '模型 module（调用模块）绑定',
    Editor: LlmModuleBindingDraftEditor,
    select: ({ module_bindings }: LlmConfigInfo) => ({ module_bindings }),
  },
  {
    title: '实时音频模型配置',
    Editor: RealtimeSpeechDraftEditor,
    select: ({ call_transport, call_setup_timeout }: LlmConfigInfo) => ({ call_transport, call_setup_timeout }),
  },
  {
    title: '组件启动',
    Editor: ComponentStartupDraftEditor,
    select: ({ component_startup }: LlmConfigInfo) => ({ component_startup }),
  },
] as const;

type ModelPanelTitle = typeof modelPanels[number]['title'];

function validateClientModelTypes(
  types: ClientModelType[],
  bindings: ModuleBinding[],
): string[] {
  const errors: string[] = [];
  const safeTypes = types || [];
  if (safeTypes.length === 0) {
    errors.push('客户端模型需求至少需要一个类型');
  }
  const typeIds = new Set<string>();
  const requirements = new Map<string, ClientModelType>();
  safeTypes.forEach((typeItem, tIndex) => {
    const typeId = (typeItem.id || '').trim();
    const name = (typeItem.name || '').trim();
    if (!typeId) {
      errors.push(`第 ${tIndex + 1} 个类型：稳定 ID 必须填写`);
      return;
    }
    if (typeIds.has(typeId)) {
      errors.push(`类型 ID「${typeId}」重复`);
      return;
    }
    typeIds.add(typeId);
    requirements.set(typeId, typeItem);
    if (!name) {
      errors.push(`类型「${typeId}」缺少显示名称`);
    }
    if (typeItem.model_kind !== 'llm' && typeItem.model_kind !== 'vlm' && typeItem.model_kind !== 'audio') {
      errors.push(`类型「${typeId}」的模型类型必须是 LLM、VLM 或音频模型`);
    }
  });
  (bindings || []).forEach((binding) => {
    const boundType = (binding.client_model_type || '').trim();
    const requirement = requirements.get(boundType);
    if (boundType && !requirement) {
      errors.push(
        `模块绑定 ${binding.kind.toUpperCase()} ${binding.path} 引用了不存在的客户端类型：${boundType}`,
      );
      return;
    }
    if (!requirement) return;
    if (requirement.model_kind !== binding.kind) {
      errors.push(`模块绑定 ${binding.path} 与客户端类型 ${boundType} 的模型类型不一致`);
    }
    if (binding.use_json && !requirement.requires_json) {
      errors.push(`模块绑定 ${binding.path} 要求 JSON，但客户端类型 ${boundType} 未声明`);
    }
    if (binding.enable_thinking && !requirement.requires_thinking) {
      errors.push(`模块绑定 ${binding.path} 要求 thinking，但客户端类型 ${boundType} 未声明`);
    }
  });
  return errors;
}

type LogEvent = {
  id: number;
  ts: string;
  level: string;
  logger_name: string;
  message: string;
  traceback?: string;
};

type DynamicAdminPost = {
  id: string;
  author_type: string;
  author_id: string;
  author_name: string;
  owner_user_id?: string | null;
  visibility: string;
  content: string;
  image_refs?: unknown[];
  source_type: string;
  source_id?: string | null;
  allow_comment: boolean;
  memory_policy?: string | null;
  memory_status?: string | null;
  memory_error?: string | null;
  reply_status?: string | null;
  reply_error?: string | null;
  status: string;
  created_at?: string | null;
  updated_at?: string | null;
  comment_count?: number;
  cursor?: string;
};

type DynamicAdminComment = {
  id: string;
  dynamic_id: string;
  author_type: string;
  author_id: string;
  author_name: string;
  owner_user_id?: string | null;
  parent_comment_id?: string | null;
  content: string;
  memory_policy?: string | null;
  memory_status?: string | null;
  memory_error?: string | null;
  reply_status?: string | null;
  reply_error?: string | null;
  status: string;
  created_at?: string | null;
  updated_at?: string | null;
  cursor?: string;
};

type Page = 'dashboard' | 'llm' | 'pipeline' | 'dynamics' | 'invite_codes' | 'config' | 'logs';

type LocalActionStatus = {
  tone: 'info' | 'success' | 'error';
  message: string;
};

async function fetchJson<T>(url: string): Promise<T> {
  const response = await fetch(url, { credentials: 'same-origin' });
  if (!response.ok) {
    throw new Error(`${response.status} ${response.statusText}`);
  }
  return response.json() as Promise<T>;
}

async function postJson<T>(url: string, payload: unknown): Promise<T> {
  const response = await fetch(url, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    credentials: 'same-origin',
    body: JSON.stringify(payload),
  });
  if (!response.ok) {
    throw new Error(`${response.status} ${response.statusText}`);
  }
  return response.json() as Promise<T>;
}

async function putJson<T>(url: string, payload: unknown): Promise<T> {
  const response = await fetch(url, {
    method: 'PUT',
    headers: { 'Content-Type': 'application/json' },
    credentials: 'same-origin',
    body: JSON.stringify(payload),
  });
  if (!response.ok) {
    throw new Error(`${response.status} ${response.statusText}`);
  }
  return response.json() as Promise<T>;
}

function formatMs(value?: number) {
  if (value === undefined || Number.isNaN(value)) {
    return '-';
  }
  if (value >= 1000) {
    return `${(value / 1000).toFixed(2)}s`;
  }
  return `${value.toFixed(0)}ms`;
}

function formatNumber(value?: number) {
  return Number(value || 0).toLocaleString('zh-CN');
}

const shanghaiDateTimeFormatter = new Intl.DateTimeFormat('zh-CN', {
  timeZone: 'Asia/Shanghai',
  year: 'numeric',
  month: '2-digit',
  day: '2-digit',
  hour: '2-digit',
  minute: '2-digit',
  second: '2-digit',
  hour12: false,
});

function formatShanghaiTime(value?: string | null) {
  if (!value) {
    return '-';
  }
  const normalized = /[zZ]|[+-]\d{2}:\d{2}$/.test(value) ? value : `${value}Z`;
  const date = new Date(normalized);
  if (Number.isNaN(date.getTime())) {
    return value;
  }
  return shanghaiDateTimeFormatter.format(date).replace(/\//g, '-');
}

function currentShanghaiTimeText() {
  return shanghaiDateTimeFormatter.format(new Date()).replace(/\//g, '-');
}

function formatQQCredentialStatus(status?: QQMusicCredentialStatus | null) {
  if (!status) {
    return '尚未刷新';
  }
  const timestamp = formatShanghaiTime(status.finished_at || status.started_at);
  const title =
    status.running ? '正在更新' :
    status.success ? '更新成功' :
    status.state === 'failed' ? '更新失败' :
    '尚未刷新';
  const lines = [`${title} · ${timestamp}`];
  if (status.message) {
    lines.push(status.message);
  }
  if (status.running) {
    lines.push('请扫描下方二维码完成 QQ 音乐登录。');
  }
  return lines.join('\n');
}

function formatSecretCategory(secret: SecretInfo) {
  if (secret.required) {
    return '必需';
  }
  if (secret.referenced) {
    return 'LLM API Key';
  }
  return '自定义';
}

function AdminGate() {
  const [status, setStatus] = useState<AdminAuthStatus | null>(null);
  const [authenticated, setAuthenticated] = useState(false);
  const [loading, setLoading] = useState(true);

  async function refresh() {
    setLoading(true);
    try {
      const nextStatus = await fetchJson<AdminAuthStatus>('/admin/api/admin-auth/status');
      setStatus(nextStatus);
      if (nextStatus.configured) {
        try {
          await fetchJson<RuntimeStatus>('/admin/api/runtime/status');
          setAuthenticated(true);
        } catch {
          setAuthenticated(false);
        }
      }
    } finally {
      setLoading(false);
    }
  }

  useEffect(() => {
    void refresh();
  }, []);

  if (loading) {
    return <div className="auth-shell"><div className="auth-panel">加载中...</div></div>;
  }
  if (!status?.configured) {
    return <AdminSetupPage onReady={refresh} />;
  }
  if (!authenticated) {
    return <AdminLoginPage onReady={() => setAuthenticated(true)} />;
  }
  return <App onLogout={() => setAuthenticated(false)} />;
}

function AdminSetupPage({ onReady }: { onReady: () => void }) {
  const [setupToken, setSetupToken] = useState('');
  const [password, setPassword] = useState('');
  const [error, setError] = useState<string | null>(null);

  async function submit() {
    try {
      await postJson('/admin/api/admin-auth/setup', { setup_token: setupToken, password });
      setError(null);
      onReady();
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  }

  return (
    <div className="auth-shell">
      <div className="auth-panel">
        <h1>初始化控制台</h1>
        <p>输入服务器本地生成的 setup token，并设置管理员密码。</p>
        {error && <div className="status error">{error}</div>}
        <input value={setupToken} onChange={(event) => setSetupToken(event.target.value)} placeholder="Setup token" />
        <input value={password} onChange={(event) => setPassword(event.target.value)} placeholder="Admin password" type="password" />
        <button onClick={submit}>完成初始化</button>
      </div>
    </div>
  );
}

function AdminLoginPage({ onReady }: { onReady: () => void }) {
  const [password, setPassword] = useState('');
  const [error, setError] = useState<string | null>(null);

  async function submit() {
    try {
      await postJson('/admin/api/admin-auth/login', { password });
      setError(null);
      onReady();
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  }

  return (
    <div className="auth-shell">
      <div className="auth-panel">
        <h1>控制台登录</h1>
        <p>需要管理员密码才能访问服务端配置和监控数据。</p>
        {error && <div className="status error">{error}</div>}
        <input value={password} onChange={(event) => setPassword(event.target.value)} placeholder="Admin password" type="password" onKeyDown={(event) => event.key === 'Enter' && void submit()} />
        <button onClick={submit}>登录</button>
      </div>
    </div>
  );
}

function App({ onLogout }: { onLogout: () => void }) {
  const [page, setPage] = useState<Page>('dashboard');

  async function logout() {
    await postJson('/admin/api/admin-auth/logout', {});
    onLogout();
  }

  return (
    <div className="app-shell">
      <aside className="sidebar">
        <div className="brand">
          <div className="brand-title">AgentLuo</div>
          <div className="brand-subtitle">Server Console</div>
        </div>
        <nav className="nav">
          <button className={page === 'dashboard' ? 'active' : ''} onClick={() => setPage('dashboard')}>首页</button>
          <button className={page === 'llm' ? 'active' : ''} onClick={() => setPage('llm')}>用量趋势</button>
          <button className={page === 'pipeline' ? 'active' : ''} onClick={() => setPage('pipeline')}>链路耗时</button>
          <button className={page === 'dynamics' ? 'active' : ''} onClick={() => setPage('dynamics')}>动态管理</button>
          <button className={page === 'config' ? 'active' : ''} onClick={() => setPage('config')}>服务配置</button>
          <button className={page === 'invite_codes' ? 'active' : ''} onClick={() => setPage('invite_codes')}>邀请码管理</button>
          <button className={page === 'logs' ? 'active' : ''} onClick={() => setPage('logs')}>异常日志</button>
          <button onClick={logout}>退出登录</button>
        </nav>
      </aside>
      <main className="content">
        {page === 'dashboard' && <DashboardPage />}
        {page === 'llm' && <LlmPage />}
        {page === 'pipeline' && <PipelinePage />}
        {page === 'dynamics' && <DynamicsPage />}
        {page === 'invite_codes' && <InviteCodesPage />}
        {page === 'config' && <ConfigPage />}
        {page === 'logs' && <LogsPage />}
      </main>
    </div>
  );
}

function usePolling<T>(url: string | null, intervalMs = 10000) {
  const [data, setData] = useState<T | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);

  useEffect(() => {
    let cancelled = false;
    setLoading(true);
    setError(null);
    setData(null);
    async function load() {
      if (!url) {
        setLoading(false);
        setData(null);
        return;
      }
      try {
        const next = await fetchJson<T>(url);
        if (!cancelled) {
          setData(next);
          setError(null);
        }
      } catch (err) {
        if (!cancelled) {
          setError(err instanceof Error ? err.message : String(err));
        }
      } finally {
        if (!cancelled) {
          setLoading(false);
        }
      }
    }
    void load();
    const timer = window.setInterval(load, intervalMs);
    return () => {
      cancelled = true;
      window.clearInterval(timer);
    };
  }, [url, intervalMs]);

  return { data, error, loading };
}

function usePostPolling<T>(url: string | null, payload: unknown, intervalMs = 10000, refreshKey = 0) {
  const [data, setData] = useState<T | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const payloadJson = JSON.stringify(payload);

  useEffect(() => {
    let cancelled = false;
    setLoading(true);
    setError(null);
    async function load() {
      if (!url) {
        setLoading(false);
        setData(null);
        return;
      }
      try {
        const next = await postJson<T>(url, JSON.parse(payloadJson));
        if (!cancelled) {
          setData(next);
          setError(null);
        }
      } catch (err) {
        if (!cancelled) {
          setError(err instanceof Error ? err.message : String(err));
        }
      } finally {
        if (!cancelled) {
          setLoading(false);
        }
      }
    }
    void load();
    const timer = window.setInterval(load, intervalMs);
    return () => {
      cancelled = true;
      window.clearInterval(timer);
    };
  }, [url, payloadJson, intervalMs, refreshKey]);

  return { data, error, loading };
}

function PageHeader({ title, subtitle }: { title: string; subtitle: string }) {
  return (
    <header className="page-header">
      <div>
        <h1>{title}</h1>
        <p>{subtitle}</p>
      </div>
      <div className="refresh-note">自动刷新</div>
    </header>
  );
}

function DashboardPage() {
  const { data, error, loading } = usePolling<DashboardSummary>('/admin/api/dashboard?days=1');
  const recentLogs = data?.recent_logs || [];

  return (
    <>
      <PageHeader title="首页" subtitle="今日服务端调用量、延迟和异常概览" />
      <StatusBar loading={loading} error={error} />
      <section className="metric-grid">
        <MetricCard title="LLM 调用" value={formatNumber(data?.llm?.call_count)} detail={`${formatNumber(data?.llm?.total_tokens)} tokens`} />
        <MetricCard title="LLM 平均耗时" value={formatMs(data?.llm?.avg_latency_ms)} detail={`${formatNumber(data?.llm?.failed_calls)} failed`} />
        <MetricCard title="Warnings" value={formatNumber(data?.logs?.warning_count)} detail="最近 24 小时" tone="warning" />
        <MetricCard title="Errors" value={formatNumber(data?.logs?.error_count)} detail="最近 24 小时" tone="danger" />
      </section>
      <section>
        <Panel title="最近异常">
          <LogTable rows={recentLogs} compact />
        </Panel>
      </section>
    </>
  );
}

type UsageRow = { ts: string; online: number | null; online_peak: number | null; calls: number; tokens: number };
type UsageSummary = {
  rows: UsageRow[]; bucket_seconds: number;
  totals: { calls: number; tokens: number; online_peak: number | null };
  latest_population: { sampled_at: string; scope_count: number } | null;
};

function TimeRange({ value, onChange, all = false }: {
  value: string; onChange: (value: string) => void; all?: boolean;
}) {
  return <div className="sub-tabs" aria-label="统计时间范围">
    {([['24h', '最近24小时'], ['7d', '最近7天'], ...(all ? [['all', '所有数据']] : [])]).map(([key, label]) =>
      <button key={key} className={value === key ? 'active' : ''} onClick={() => onChange(key)}>{label}</button>)}
  </div>;
}

function LlmPage() {
  const [window, setWindow] = useState('24h');
  const [hover, setHover] = useState<number | null>(null);
  const { data, error, loading } = usePolling<UsageSummary>(`/admin/api/metrics/usage?window=${window}`, 60000);
  const { data: modules, error: providerError } = usePolling<LlmSummary>(`/admin/api/llm/summary?days=${window === '24h' ? 1 : 7}`, 60000);
  const latest = data?.latest_population;
  const stale = latest && Date.now() - Date.parse(latest.sampled_at) > 10 * 60 * 1000;
  const selected = hover === null ? null : data?.rows[hover];
  return <>
    <PageHeader title="用量趋势" subtitle="在线规模、LLM 调用量和 Token 用量 · 北京时间 UTC+8" />
    <TimeRange value={window} onChange={value => { setWindow(value); setHover(null); }} />
    <StatusBar loading={loading} error={error} />
    <section className="metric-grid">
      <MetricCard title="当前在线估计" value={latest ? formatNumber(latest.scope_count) : '—'}
        detail={latest ? `${stale ? '采样已过期 · ' : ''}${formatShanghaiTime(latest.sampled_at)}` : '暂无采样'} />
      <MetricCard title="在线峰值" value={data?.totals.online_peak == null ? '—' : formatNumber(data.totals.online_peak)} detail="所选范围的采样峰值" />
      <MetricCard title="LLM 调用总量" value={formatNumber(data?.totals.calls)} detail="所选时间范围" />
      <MetricCard title="Token 总量" value={formatNumber(data?.totals.tokens)} detail="所选时间范围" />
    </section>
    <Panel title="分时趋势">
      <p className="metrics-note">在线规模按用户和角色去重，包含断线保留及回收中的 Stage。每5分钟采样，缺失处断线；
        {window === '24h' ? '调用与 Token 按5分钟累计。' : '在线按小时取有效样本平均，调用与 Token 按小时累计。'}</p>
      <div className="usage-readout" aria-live="polite">{selected ? <>
        {formatShanghaiTime(selected.ts)} · 在线 {selected.online == null ? '—' : formatNumber(selected.online)}
        {window === '7d' && selected.online_peak != null ? `（峰值 ${selected.online_peak}）` : ''}
        {' · '}调用 {formatNumber(selected.calls)} · Token {formatNumber(selected.tokens)}
      </> : '移动到任一图表，查看同一时间的三项指标'}</div>
      {(['online', 'calls', 'tokens'] as const).map(metric => <UsageChart key={metric} rows={data?.rows || []}
        metric={metric} selected={hover} onSelect={setHover} />)}
    </Panel>
    <Panel title="服务端供应商请求">
      <p className="metrics-note">按发起时间统计文本、向量化、重排和决策请求。每次重试单独计数，不含客户端代执行。
        未结算包括进行中和中断后未写回的请求。用量仅汇总已知值，不能直接当作账单。</p>
      {providerError ? <p role="alert">供应商请求统计加载失败</p> : modules && <ProviderTables data={modules} />}
    </Panel>
    {modules?.rerank && <Panel title="记忆重排"><RerankTable data={modules.rerank} /></Panel>}
    <Panel title="模块统计"><div className="table-overflow"><LlmModuleTable rows={modules?.by_module || []} /></div></Panel>
  </>;
}

const providerStates: Record<string, string> = {
  started: '未结算', success: '成功', cancelled: '取消', network_error: '网络失败',
  http_error: 'HTTP 失败', response_error: '响应异常',
};
const providerKinds: Record<string, string> = { llm: '文本', embedding: '向量化', rerank: '重排', decision: '决策' };
const knownTokens = (value: number | null) => value == null ? '—' : formatNumber(value);

function ProviderTables({ data }: { data: LlmSummary }) {
  if (!data.provider_requests?.length) return <p>当前时间范围暂无服务端请求记录。</p>;
  return <>
    <div className="table-overflow"><table>
      <thead><tr>{['类别','模型','请求','成功','取消','网络失败','HTTP 失败','响应异常','未结算','缺用量','输入','其中缓存','输出','已知总量'].map(label =>
        <th key={label}>{label}</th>)}</tr></thead>
      <tbody>{data.provider_requests.map(r => <tr key={r.kind + ':' + r.model}>
        <td>{providerKinds[r.kind] || r.kind}</td><td>{r.model}</td>
        {[r.attempts,r.succeeded,r.cancelled,r.network_errors,r.http_errors,r.response_errors,r.unfinished,r.missing_usage,
          r.input_tokens,r.cached_tokens,r.output_tokens,r.total_tokens].map((v,i) => <td key={i}>{knownTokens(v)}</td>)}
      </tr>)}</tbody>
    </table></div>
    <details><summary>最近 50 次请求（北京时间）</summary>
      <div className="table-overflow"><table>
        <thead><tr>{['发起时间','模型','模块','状态','HTTP','错误类型','总量','供应商请求编号','响应编号'].map(label =>
          <th key={label}>{label}</th>)}</tr></thead>
        <tbody>{data.recent_provider_requests?.map(r => <tr key={r.attempt_id}>
          <td>{formatShanghaiTime(r.started_at)}</td><td>{r.model}</td><td>{r.module || providerKinds[r.kind]}</td>
          <td>{providerStates[r.status] || r.status}</td><td>{r.http_status ?? '—'}</td><td>{r.error_type ?? '—'}</td>
          <td>{knownTokens(r.total_tokens)}</td><td>{r.request_id ?? '—'}</td><td>{r.response_id ?? '—'}</td>
        </tr>)}</tbody>
      </table></div>
    </details>
  </>;
}

function RerankTable({ data }: { data: RerankSummary }) {
  if (!data.attempts) return <p>当前时间范围暂无重排明细。</p>;
  return <>
    <p>共 {data.attempts} 次重排，平均每次提交 {(data.documents / data.attempts).toFixed(1)} 份文档，
      累计复用 {data.duplicates} 份评分。{data.completed} 次完成筛选，平均入选 {data.avg_selected?.toFixed(1) ?? '—'} 个对象，
      记忆提示平均 {data.avg_prompt_chars?.toFixed(0) ?? '—'} 字符。</p>
    <p className="metrics-note">已返回用量 {data.reported} 次，输入共 {knownTokens(data.input_tokens)} Token。
      只统计启用明细后的请求。字符数与供应商 Token 分开计算。原排名按入选顺序列出各对象在各召回批次中的最佳位置。</p>
    <details><summary>最近 50 次重排（北京时间）</summary>
      <div className="table-overflow"><table>
        <thead><tr>{['发起时间','状态','分组','复用','发送','输入 Token','入选对象','入选材料','原排名','记忆提示字符',
          '查询字符','话题字符','近期对话字符','画像字符','文档字符','批次','向量','关键词','融合','直接命中','返回节点',
          '继承节点','排除近期材料','预算用量','模型','供应商请求编号'].map(label => <th key={label}>{label}</th>)}</tr></thead>
        <tbody>{data.recent.map(r => <tr key={r.attempt_id}>
          <td>{formatShanghaiTime(r.started_at)}</td><td>{providerStates[r.status] || r.status}</td>
          <td>{r.grouped}</td><td>{r.duplicates}</td><td>{r.documents}</td><td>{knownTokens(r.input_tokens)}</td>
          <td>{r.selected ?? '—'}</td><td>{r.materials ?? '—'}</td>
          <td>{r.original_ranks?.map(rank => rank ?? '无').join('、') || '—'}</td><td>{r.prompt_chars ?? '—'}</td>
          <td>{r.query_chars}</td><td>{r.topic_chars}</td><td>{r.history_chars}</td><td>{r.profile_chars}</td>
          <td>{r.document_chars}</td><td>{r.batches}</td><td>{r.vector}</td><td>{r.keyword}</td><td>{r.fused}</td>
          <td>{r.direct}</td><td>{r.candidates}</td><td>{r.inherited}</td><td>{r.recent_excluded}</td>
          <td>{r.selection_units ?? '—'}</td><td>{r.model}</td><td>{r.request_id ?? '—'}</td>
        </tr>)}</tbody>
      </table></div>
    </details>
  </>;
}

function UsageChart({ rows, metric, selected, onSelect }: {
  rows: UsageRow[]; metric: 'online' | 'calls' | 'tokens'; selected: number | null; onSelect: (index: number | null) => void;
}) {
  const titles = { online: '在线规模（估计）', calls: 'LLM 调用次数', tokens: 'Token 用量' };
  const [compact, setCompact] = useState(() => globalThis.matchMedia('(max-width: 760px)').matches);
  useEffect(() => {
    const media = globalThis.matchMedia('(max-width: 760px)');
    const update = () => setCompact(media.matches);
    media.addEventListener('change', update);
    return () => media.removeEventListener('change', update);
  }, []);
  const width = compact ? 420 : 960, height = 160, left = 55, right = 25, top = 14, bottom = 34;
  const maximum = Math.max(1, ...rows.map(row => row[metric] ?? 0));
  const x = (index: number) => left + index / Math.max(1, rows.length - 1) * (width - left - right);
  const y = (value: number) => top + (1 - value / maximum) * (height - top - bottom);
  let connected = false;
  const path = rows.map((row, index) => {
    const value = row[metric];
    if (value == null) { connected = false; return ''; }
    const command = connected ? 'L' : 'M'; connected = true;
    return `${command}${x(index)},${y(value)}`;
  }).join(' ');
  return <div className="usage-chart">
    <h3>{titles[metric]}</h3>
    {!rows.length ? <p className="empty-state">暂无时段数据</p> : <svg viewBox={`0 0 ${width} ${height}`}
      role="img" aria-label={titles[metric]} tabIndex={0}
      onKeyDown={event => { if (event.key === 'ArrowRight' || event.key === 'ArrowLeft') {
        event.preventDefault(); onSelect(Math.max(0, Math.min(rows.length - 1, (selected ?? 0) + (event.key === 'ArrowRight' ? 1 : -1))));
      } }}
      onMouseMove={event => { const box = event.currentTarget.getBoundingClientRect();
        const local = (event.clientX - box.left) / box.width * width;
        onSelect(Math.max(0, Math.min(rows.length - 1, Math.round((local - left) / (width - left - right) * (rows.length - 1)))));
      }}>
      {[0, .5, 1].map(ratio => <g key={ratio}>
        <line className="chart-grid-line" x1={left} x2={width - right} y1={y(maximum * ratio)} y2={y(maximum * ratio)} />
        <text className="chart-y-label" x={left - 8} y={y(maximum * ratio) + 4} textAnchor="end">{formatNumber(maximum * ratio)}</text>
      </g>)}
      <path className="chart-line" fill="none" d={path} />
      {rows.map((row, index) => row[metric] != null &&
        (index === 0 || rows[index - 1][metric] == null) &&
        (index === rows.length - 1 || rows[index + 1][metric] == null)
        ? <circle key={row.ts} className="chart-point" cx={x(index)} cy={y(row[metric]!)} r="3" /> : null)}
      {(compact ? [0, .5, 1] : [0, .25, .5, .75, 1]).map(ratio => { const index = Math.round(ratio * (rows.length - 1)); return <text
        key={ratio} className="chart-x-label" x={x(index)} y={height - 8} textAnchor="middle">
        {new Intl.DateTimeFormat('zh-CN', { timeZone: 'Asia/Shanghai', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', hour12: false }).format(new Date(rows[index].ts))}
      </text>; })}
      {selected != null && selected < rows.length && <line className="usage-cursor" x1={x(selected)} x2={x(selected)} y1={top} y2={height - bottom} />}
    </svg>}
  </div>;
}

function LlmModuleTable({ rows }: { rows: Array<Record<string, string | number | null>> }) {
  return (
    <table>
      <thead>
        <tr>
          <th>Module</th>
          <th>接口</th>
          <th>Model</th>
          <th>Calls</th>
          <th>Tokens</th>
          <th>Avg Tokens</th>
          <th>Avg Prompt</th>
          <th>Avg Completion</th>
          <th>Avg</th>
          <th>Failed</th>
        </tr>
      </thead>
      <tbody>
        {rows.map((row, index) => (
          <tr key={index}>
            <td>{String(row.module_name || '-')}</td>
            <td>{String(row.interface_name || '-')}</td>
            <td>{String(row.model_name || '-')}</td>
            <td>{formatNumber(Number(row.call_count || 0))}</td>
            <td>{formatNumber(Number(row.total_tokens || 0))}</td>
            <td>{formatNumber(Number(row.avg_total_tokens || 0))}</td>
            <td>{formatNumber(Number(row.avg_prompt_tokens || 0))}</td>
            <td>{formatNumber(Number(row.avg_completion_tokens || 0))}</td>
            <td>{formatMs(Number(row.avg_latency_ms || 0))}</td>
            <td>{formatNumber(Number(row.failed_calls || 0))}</td>
          </tr>
        ))}
        {rows.length === 0 && (
          <tr>
            <td colSpan={10} className="empty-state">暂无 LLM 调用数据</td>
          </tr>
        )}
      </tbody>
    </table>
  );
}

type LatencyGroups = {
  since: string | null; until: string;
  groups: Array<{ id: string; title: string; outcomes: Record<string, number>;
    rows: Array<LatencySummary & { key: string; label: string }> }>;
};

function PipelinePage() {
  const [window, setWindow] = useState('24h');
  const { data, error, loading } = usePolling<LatencyGroups>(`/admin/api/metrics/latency?window=${window}`, 60000);
  const notes: Record<string, string> = {
    chat: '总耗时从本批最早输入准备完成算起，结束于首段文本被服务端输出层接纳；不代表客户端收到。',
    call: 'ACK 表示客户端确认接纳音频。说话结束估计到供应商判停发生在 ACK 总耗时之前。检索可能与模型生成重叠，各行的样本范围也可能不同。',
    tts: '首包以 worker 生成有效音频为准。排队包含线程池、合成锁和 worker 等待；无首包的请求不填零。',
    stage_chat: '完整回收包含停止任务、维护和上下文关闭；90秒预算仅针对维护。',
    stage_call: '同次回收的多次停止或清理先累计再统计；清理包含部分停止任务，不能将所有行直接相加。',
  };
  const outcomeLabels: Record<string, string> = { success: '成功', error: '失败', cancelled: '取消', incomplete: '未完成', pending: '处理中', timeout: '超时', empty: '无音频', worker_lost: 'worker中断' };
  return <>
    <PageHeader title="链路耗时" subtitle="聊天、通话、TTS 与 Stage 回收 · 各阶段仅统计有效样本" />
    <TimeRange value={window} onChange={setWindow} all />
    <StatusBar loading={loading} error={error} />
    {data && <p className="metrics-note">{data.since ? formatShanghaiTime(data.since) : '暂无记录'} 至 {formatShanghaiTime(data.until)} · UTC+8
      {window === 'all' && ' · 所有数据指指标库当前保留的数据'}</p>}
    {data?.groups.map(group => <Panel key={group.id} title={group.title}>
      <p className="metrics-note">{notes[group.id]}</p>
      <p className="metrics-outcomes">{group.id === 'call'
        ? `全部轮次 ${Object.values(group.outcomes).reduce((sum, count) => sum + count, 0)} · 已收到首包 ACK ${group.outcomes.success ?? 0} · 已结束且无 ACK ${group.outcomes.incomplete ?? 0} · 待确认 ${group.outcomes.pending ?? 0}`
        : Object.entries(group.outcomes).map(([key, count]) => `${outcomeLabels[key] || key} ${count}`).join(' · ') || '暂无请求记录'}</p>
      <div className="table-overflow"><table><thead><tr><th>环节</th><th>样本数</th><th>平均</th><th>P50</th><th>P90</th><th>P99</th></tr></thead>
        <tbody>{group.rows.map(row => <tr key={row.key}><td>{row.label}</td><td>{row.count}</td>
          {(['avg_ms', 'p50_ms', 'p90_ms', 'p99_ms'] as const).map(field => <td key={field}>{row.count ? formatMs(row[field]) : '—'}</td>)}
        </tr>)}</tbody></table></div>
    </Panel>)}
  </>;
}

function DynamicsPage() {
  const [ownerQuery, setOwnerQuery] = useState('');
  const [authorType, setAuthorType] = useState('');
  const [sourceType, setSourceType] = useState('');
  const [statusFilter, setStatusFilter] = useState('');
  const [createdAfter, setCreatedAfter] = useState('');
  const [createdBefore, setCreatedBefore] = useState('');
  const [refreshNonce, setRefreshNonce] = useState(0);
  const [systemContent, setSystemContent] = useState('');
  const [systemSourceType, setSystemSourceType] = useState('system_notice');
  const [systemSourceId, setSystemSourceId] = useState('');
  const [systemAllowComment, setSystemAllowComment] = useState(false);
  const [systemPublishStatus, setSystemPublishStatus] = useState<LocalActionStatus | null>(null);
  const [systemPublishing, setSystemPublishing] = useState(false);

  const query = useMemo(() => {
    const params = new URLSearchParams({ limit: '100' });
    params.set('_', String(refreshNonce));
    if (ownerQuery.trim()) {
      params.set('owner_user_id', ownerQuery.trim());
    }
    if (authorType) {
      params.set('author_type', authorType);
    }
    if (sourceType) {
      params.set('source_type', sourceType);
    }
    if (statusFilter) {
      params.set('status', statusFilter);
    }
    if (createdAfter) {
      params.set('created_after', createdAfter);
    }
    if (createdBefore) {
      params.set('created_before', createdBefore);
    }
    return params.toString();
  }, [authorType, createdAfter, createdBefore, ownerQuery, refreshNonce, sourceType, statusFilter]);

  const { data, error, loading } = usePolling<{ items: DynamicAdminPost[]; has_more: boolean; next_cursor: string | null }>(
    `/admin/api/dynamics?${query}`,
    15000,
  );
  const rows = data?.items || [];

  const [selectedDynamicId, setSelectedDynamicId] = useState<string | null>(null);

  useEffect(() => {
    if (!rows.length) {
      setSelectedDynamicId(null);
      return;
    }
    if (!selectedDynamicId || !rows.some((row) => row.id === selectedDynamicId)) {
      setSelectedDynamicId(rows[0].id);
    }
  }, [rows, selectedDynamicId]);

  const selected = rows.find((row) => row.id === selectedDynamicId) || null;
  const commentQuery = useMemo(() => {
    if (!selectedDynamicId) {
      return null;
    }
    const params = new URLSearchParams({ limit: '200' });
    if (ownerQuery.trim()) {
      params.set('owner_user_id', ownerQuery.trim());
    }
    if (createdAfter) {
      params.set('created_after', createdAfter);
    }
    if (createdBefore) {
      params.set('created_before', createdBefore);
    }
    return `/admin/api/dynamics/${encodeURIComponent(selectedDynamicId)}/comments?${params.toString()}`;
  }, [createdAfter, createdBefore, ownerQuery, selectedDynamicId]);

  const { data: commentData, error: commentError, loading: commentLoading } = usePolling<{ items: DynamicAdminComment[] }>(
    commentQuery,
    15000,
  );
  const comments = commentData?.items || [];

  const waitingReplyCount = rows.filter((row) => row.reply_status === 'pending').length;
  const waitingMemoryCount = rows.filter((row) => row.memory_status === 'pending').length;
  const failedCount = rows.filter((row) => row.reply_status === 'failed' || row.memory_status === 'failed').length;

  async function publishSystemDynamic() {
    const content = systemContent.trim();
    if (!content) {
      setSystemPublishStatus({ tone: 'error', message: '系统动态内容不能为空' });
      return;
    }
    setSystemPublishing(true);
    setSystemPublishStatus({ tone: 'info', message: '正在发布系统动态...' });
    try {
      const result = await postJson<{ ok: boolean; item: DynamicAdminPost }>('/admin/api/dynamics/system', {
        content,
        source_type: systemSourceType.trim() || 'system_notice',
        source_id: systemSourceId.trim() || null,
        visibility: 'global',
        allow_comment: systemAllowComment,
      });
      setSystemContent('');
      setSystemPublishStatus({
        tone: 'success',
        message: `发布成功 · ${result.item.id}`,
      });
      setAuthorType('');
      setSourceType('');
      setRefreshNonce((value) => value + 1);
    } catch (err) {
      setSystemPublishStatus({
        tone: 'error',
        message: err instanceof Error ? err.message : String(err),
      });
    } finally {
      setSystemPublishing(false);
    }
  }

  return (
    <>
      <PageHeader title="动态管理" subtitle="查看用户动态、天依动态、系统通知，以及评论、回复和记忆处理状态" />
      <StatusBar loading={loading} error={error} />
      <section className="metric-grid">
        <MetricCard title="当前动态" value={formatNumber(rows.length)} detail={data?.has_more ? '当前页前 100 条' : '当前筛选结果'} />
        <MetricCard title="待回复" value={formatNumber(waitingReplyCount)} detail="reply_status = pending" />
        <MetricCard title="待记忆" value={formatNumber(waitingMemoryCount)} detail="memory_status = pending" />
        <MetricCard title="失败项" value={formatNumber(failedCount)} detail="reply/memory failed" tone={failedCount ? 'danger' : undefined} />
      </section>

      <Panel title="发布系统动态">
        <div className="system-dynamic-publisher">
          <textarea
            value={systemContent}
            onChange={(event) => setSystemContent(event.target.value)}
            placeholder="输入要展示给所有用户的系统通知"
            rows={4}
          />
          <div className="system-dynamic-controls">
            <input
              value={systemSourceType}
              onChange={(event) => setSystemSourceType(event.target.value)}
              placeholder="source_type"
            />
            <input
              value={systemSourceId}
              onChange={(event) => setSystemSourceId(event.target.value)}
              placeholder="source_id，可选"
            />
            <label className="checkbox-line">
              <input
                type="checkbox"
                checked={systemAllowComment}
                onChange={(event) => setSystemAllowComment(event.target.checked)}
              />
              允许评论
            </label>
            <button onClick={publishSystemDynamic} disabled={systemPublishing || !systemContent.trim()}>
              {systemPublishing ? '发布中...' : '发布'}
            </button>
          </div>
          {systemPublishStatus && (
            <div className={`inline-status ${systemPublishStatus.tone === 'error' ? 'error' : systemPublishStatus.tone === 'success' ? 'success' : ''}`}>
              {systemPublishStatus.message}
            </div>
          )}
        </div>
      </Panel>

      <Panel title="筛选">
        <div className="filter-row dynamic-filter-row">
          <input value={ownerQuery} onChange={(event) => setOwnerQuery(event.target.value)} placeholder="owner_user_id" />
          <select value={authorType} onChange={(event) => setAuthorType(event.target.value)}>
            <option value="">全部作者</option>
            <option value="user">用户</option>
            <option value="agent">天依</option>
            <option value="system">系统</option>
          </select>
          <select value={sourceType} onChange={(event) => setSourceType(event.target.value)}>
            <option value="">全部来源</option>
            <option value="user_post">用户动态</option>
            <option value="citywalk">城市漫步</option>
            <option value="diary">天依日记</option>
            <option value="song_learned">学歌完成</option>
            <option value="system_notice">系统通知</option>
          </select>
          <select value={statusFilter} onChange={(event) => setStatusFilter(event.target.value)}>
            <option value="">全部状态</option>
            <option value="published">published</option>
            <option value="hidden">hidden</option>
            <option value="deleted">deleted</option>
          </select>
          <input type="datetime-local" value={createdAfter} onChange={(event) => setCreatedAfter(event.target.value)} />
          <input type="datetime-local" value={createdBefore} onChange={(event) => setCreatedBefore(event.target.value)} />
        </div>
      </Panel>

      <section className="dynamic-layout">
        <Panel title="动态列表" className="scroll-panel dynamic-list-panel">
          <div className="dynamic-card-list">
            {rows.map((row) => (
              <button
                key={row.id}
                className={`dynamic-card ${row.id === selectedDynamicId ? 'active' : ''}`}
                onClick={() => setSelectedDynamicId(row.id)}
              >
                <div className="dynamic-card-head">
                  <div>
                    <strong>{row.author_name}</strong>
                    <span className="pill">{row.author_type}</span>
                    <span className="pill">{row.source_type}</span>
                  </div>
                  <div className="mono">{row.id.slice(0, 8)}</div>
                </div>
                <div className="dynamic-card-meta">
                  <span>{row.created_at || '-'}</span>
                  <span>owner {row.owner_user_id || '-'}</span>
                  <span>{row.visibility}</span>
                </div>
                <div className="dynamic-card-content">{row.content || '-'}</div>
                <div className="dynamic-card-status">
                  <span className={`pill ${row.reply_status === 'failed' ? 'error' : row.reply_status === 'pending' ? 'warning' : 'success'}`}>
                    reply {row.reply_status || '-'}
                  </span>
                  <span className={`pill ${row.memory_status === 'failed' ? 'error' : row.memory_status === 'pending' ? 'warning' : 'success'}`}>
                    memory {row.memory_status || '-'}
                  </span>
                  <span className="pill">{formatNumber(row.comment_count || 0)} comments</span>
                </div>
              </button>
            ))}
            {rows.length === 0 && <div className="empty-state">当前筛选条件下没有动态</div>}
          </div>
        </Panel>

        <div>
          <Panel title="动态详情">
            {selected ? (
              <div className="dynamic-detail-grid">
                <ReadBlock title="内容" value={selected.content} />
                <ReadBlock
                  title="元信息"
                  value={[
                    `id: ${selected.id}`,
                    `author: ${selected.author_name} (${selected.author_type})`,
                    `owner_user_id: ${selected.owner_user_id || '-'}`,
                    `source_type: ${selected.source_type}`,
                    `visibility: ${selected.visibility}`,
                    `allow_comment: ${String(selected.allow_comment)}`,
                    `created_at: ${selected.created_at || '-'}`,
                    `updated_at: ${selected.updated_at || '-'}`,
                  ].join('\n')}
                />
                <ReadBlock
                  title="回复状态"
                  value={[
                    `reply_status: ${selected.reply_status || '-'}`,
                    selected.reply_error ? `reply_error: ${selected.reply_error}` : '',
                  ].filter(Boolean).join('\n') || '-'}
                />
                <ReadBlock
                  title="记忆状态"
                  value={[
                    `memory_policy: ${selected.memory_policy || '-'}`,
                    `memory_status: ${selected.memory_status || '-'}`,
                    selected.memory_error ? `memory_error: ${selected.memory_error}` : '',
                  ].filter(Boolean).join('\n') || '-'}
                />
              </div>
            ) : (
              <div className="empty-state">请选择一条动态</div>
            )}
          </Panel>

          <Panel title={`评论列表 (${formatNumber(comments.length)})`} className="scroll-panel dynamic-comments-panel">
            {commentLoading && <div className="inline-status">评论加载中...</div>}
            {commentError && <div className="inline-status error">评论请求失败：{commentError}</div>}
            {!commentLoading && !commentError && comments.length === 0 && <div className="empty-state">暂无评论</div>}
            <div className="dynamic-comment-list">
              {comments.map((comment) => (
                <article key={comment.id} className="dynamic-comment-card">
                  <div className="dynamic-comment-head">
                    <div>
                      <strong>{comment.author_name}</strong>
                      <span className="pill">{comment.author_type}</span>
                    </div>
                    <div>{comment.created_at || '-'}</div>
                  </div>
                  <div className="dynamic-comment-meta">
                    owner {comment.owner_user_id || '-'} · parent {comment.parent_comment_id || '-'}
                  </div>
                  <div className="dynamic-comment-content">{comment.content}</div>
                  <div className="dynamic-card-status">
                    <span className={`pill ${comment.reply_status === 'failed' ? 'error' : comment.reply_status === 'pending' ? 'warning' : 'success'}`}>
                      reply {comment.reply_status || '-'}
                    </span>
                    <span className={`pill ${comment.memory_status === 'failed' ? 'error' : comment.memory_status === 'pending' ? 'warning' : 'success'}`}>
                      memory {comment.memory_status || '-'}
                    </span>
                  </div>
                  {(comment.reply_error || comment.memory_error) ? (
                    <div className="dynamic-comment-errors">
                      {comment.reply_error && <div>reply_error: {comment.reply_error}</div>}
                      {comment.memory_error && <div>memory_error: {comment.memory_error}</div>}
                    </div>
                  ) : null}
                </article>
              ))}
            </div>
          </Panel>
        </div>
      </section>
    </>
  );
}

type InviteCodeRow = {
  code: string;
  is_used: boolean;
  disabled: boolean;
  created_at?: string | null;
  used_at?: string | null;
  user_id?: string | null;
  username?: string | null;
  nickname?: string | null;
  can_use?: boolean;
};

function InviteCodesPage() {
  const [statusFilter, setStatusFilter] = useState('');
  const [searchQuery, setSearchQuery] = useState('');
  const [refreshNonce, setRefreshNonce] = useState(0);
  const [genCount, setGenCount] = useState('5');
  const [genCodes, setGenCodes] = useState<string[]>([]);
  const [genStatus, setGenStatus] = useState<LocalActionStatus | null>(null);
  const [genBusy, setGenBusy] = useState(false);

  const queryPayload = useMemo(() => ({
    limit: 500,
    status: statusFilter || null,
    search: searchQuery.trim() || null,
  }), [searchQuery, statusFilter]);

  const { data, error, loading } = usePostPolling<{ items: InviteCodeRow[]; total: number }>(
    '/admin/api/invite-codes/query',
    queryPayload,
    10000,
    refreshNonce,
  );
  const rows = data?.items || [];

  const canUse = (row: InviteCodeRow) => row.can_use ?? (!row.is_used && !row.disabled);
  const unusedCount = rows.filter((row) => !row.is_used).length;
  const availableCount = rows.filter(canUse).length;
  const usedCount = rows.filter((row) => row.is_used).length;
  const disabledCount = rows.filter((row) => row.disabled).length;

  async function generateCodes() {
    const count = Number.parseInt(genCount, 10);
    if (!Number.isFinite(count) || count < 1 || count > 100) {
      setGenCodes([]);
      setGenStatus({ tone: 'error', message: '生成数量需在 1-100 之间' });
      return;
    }
    setGenBusy(true);
    setGenCodes([]);
    setGenStatus({ tone: 'info', message: '正在生成...' });
    try {
      const result = await postJson<{ ok: boolean; codes: string[] }>('/admin/api/invite-codes/generate', { count });
      setGenCodes(result.codes);
      setGenStatus({ tone: 'success', message: `已生成 ${result.codes.length} 个邀请码` });
      setRefreshNonce((value) => value + 1);
    } catch (err) {
      setGenStatus({ tone: 'error', message: err instanceof Error ? err.message : String(err) });
    } finally {
      setGenBusy(false);
    }
  }

  async function copyCode(code: string) {
    try {
      await navigator.clipboard.writeText(code);
      setGenStatus({ tone: 'success', message: `已复制 ${code}` });
    } catch {
      setGenStatus({ tone: 'error', message: '复制失败，请手动复制' });
    }
  }

  async function setCodeDisabled(row: InviteCodeRow, disabled: boolean) {
    try {
      await postJson<{ ok: boolean; message: string }>(
        '/admin/api/invite-codes/set-disabled',
        { code: row.code, disabled },
      );
      setRefreshNonce((value) => value + 1);
    } catch (err) {
      alert(err instanceof Error ? err.message : String(err));
    }
  }

  async function deleteCode(row: InviteCodeRow) {
    if (!window.confirm(`确定删除邀请码 ${row.code} 吗？`)) {
      return;
    }
    try {
      await postJson<{ ok: boolean; message: string }>('/admin/api/invite-codes/delete', { code: row.code });
      setRefreshNonce((value) => value + 1);
    } catch (err) {
      alert(err instanceof Error ? err.message : String(err));
    }
  }

  return (
    <>
      <PageHeader title="邀请码管理" subtitle="查看使用情况、批量生成并启用或禁用邀请码" />
      <StatusBar loading={loading} error={error} />
      <section className="metric-grid">
        <MetricCard title="当前列表" value={formatNumber(rows.length)} detail={data?.total !== undefined ? `共 ${formatNumber(data.total)} 条` : '当前页'} />
        <MetricCard title="未使用" value={formatNumber(unusedCount)} detail="尚未绑定用户" />
        <MetricCard title="可注册" value={formatNumber(availableCount)} detail="未使用且未禁用" />
        <MetricCard title="已使用" value={formatNumber(usedCount)} detail="已绑定用户" />
        <MetricCard title="已禁用" value={formatNumber(disabledCount)} detail="不可注册或重置" tone={disabledCount ? 'warning' : undefined} />
      </section>

      <Panel title="生成邀请码">
        <div className="system-dynamic-publisher">
          <div className="system-dynamic-controls">
            <input
              type="number"
              min={1}
              max={100}
              value={genCount}
              onChange={(event) => setGenCount(event.target.value)}
              placeholder="生成数量"
            />
            <button onClick={generateCodes} disabled={genBusy}>
              {genBusy ? '生成中...' : '生成'}
            </button>
          </div>
          {genStatus && (
            <div className={`inline-status ${genStatus.tone === 'error' ? 'error' : genStatus.tone === 'success' ? 'success' : ''}`}>
              {genStatus.message}
            </div>
          )}
          {genCodes.length > 0 && (
            <div className="invite-code-result">
              {genCodes.map((code) => (
                <button key={code} className="mono invite-code-copy" onClick={() => copyCode(code)} title="点击复制">
                  {code}
                </button>
              ))}
            </div>
          )}
        </div>
      </Panel>

      <Panel title="筛选">
        <div className="filter-row">
          <select value={statusFilter} onChange={(event) => setStatusFilter(event.target.value)}>
            <option value="">全部状态</option>
            <option value="unused">可注册</option>
            <option value="used">已使用</option>
            <option value="disabled">已禁用</option>
          </select>
          <input value={searchQuery} onChange={(event) => setSearchQuery(event.target.value)} placeholder="按邀请码搜索" />
        </div>
      </Panel>

      <Panel title="邀请码列表">
        <div className="invite-code-table-scroll">
          <table>
            <thead>
              <tr>
                <th>邀请码</th>
                <th>使用状态</th>
                <th>可注册</th>
                <th>创建时间</th>
                <th>使用时间</th>
                <th>使用者</th>
                <th>操作</th>
              </tr>
            </thead>
            <tbody>
              {rows.map((row) => (
                <tr key={row.code}>
                  <td className="mono">{row.code}</td>
                  <td>
                    <span className={`pill ${row.is_used ? 'warning' : 'success'}`}>
                      {row.is_used ? '已使用' : '未使用'}
                    </span>
                  </td>
                  <td>
                    <span className={`pill ${canUse(row) ? 'success' : 'error'}`}>
                      {canUse(row) ? '可以' : '不可以'}
                    </span>
                  </td>
                  <td>{row.created_at || '-'}</td>
                  <td>{row.used_at || '-'}</td>
                  <td>{row.username ? `${row.username}${row.nickname ? `（${row.nickname}）` : ''}` : row.user_id || '-'}</td>
                  <td>
                    <div className="row-actions">
                      <button onClick={() => setCodeDisabled(row, !row.disabled)}>
                        {row.disabled ? '启用' : '禁用'}
                      </button>
                      <button onClick={() => deleteCode(row)} disabled={row.is_used || row.disabled}>
                        删除
                      </button>
                    </div>
                  </td>
                </tr>
              ))}
              {rows.length === 0 && (
                <tr>
                  <td colSpan={7}>当前筛选条件下没有邀请码</td>
                </tr>
              )}
            </tbody>
          </table>
        </div>
      </Panel>
    </>
  );
}

function ConfigPage() {
  const { data: runtime, error: runtimeError, loading: runtimeLoading } = usePolling<RuntimeStatus>('/admin/api/runtime/status', 5000);
  const [secretRefreshNonce, setSecretRefreshNonce] = useState(0);
  const { data: secrets, error: secretError, loading: secretLoading } = usePolling<SecretStatus>(`/admin/api/secrets/status?nonce=${secretRefreshNonce}`, 10000);
  const { data: validation, error: validationError, loading: validationLoading } = usePolling<RuntimeValidation>('/admin/api/config/validation', 10000);
  const { data: qqCredentialStatus, error: qqCredentialError, loading: qqCredentialLoading } = usePolling<QQMusicCredentialStatus>('/admin/api/qq-music/credential/status', 3000);
  const [savedConfig, setSavedConfig] = useState<LlmConfigInfo | null>(null);
  const [panelDrafts, setPanelDrafts] = useState<Partial<Record<ModelPanelTitle, Partial<LlmConfigInfo>>>>({});
  const [llmLoading, setLlmLoading] = useState(true);
  const [secretUpdates, setSecretUpdates] = useState<Record<string, string>>({});
  const [actionError, setActionError] = useState<string | null>(null);
  const [actionMessage, setActionMessage] = useState<string | null>(null);
  const [runtimeOverride, setRuntimeOverride] = useState<RuntimeStatus | null>(null);
  const [qqCredentialOverride, setQqCredentialOverride] = useState<QQMusicCredentialStatus | null>(null);
  const [qrImageNonce, setQrImageNonce] = useState(0);
  const [llmApplyStatus, setLlmApplyStatus] = useState<(LocalActionStatus & { panel: ModelPanelTitle }) | null>(null);
  const [applyingPanel, setApplyingPanel] = useState<ModelPanelTitle | null>(null);
  const [newSecretKey, setNewSecretKey] = useState('');
  const [newSecretValue, setNewSecretValue] = useState('');

  async function loadLlmConfig() {
    setLlmLoading(true);
    try {
      setSavedConfig(await fetchJson<LlmConfigInfo>('/admin/api/llm/config'));
      setActionError(null);
    } catch (err) {
      setActionError(err instanceof Error ? err.message : String(err));
    } finally {
      setLlmLoading(false);
    }
  }

  useEffect(() => {
    void loadLlmConfig();
  }, []);

  useEffect(() => {
    if (!runtime || !runtimeOverride) {
      return;
    }
    const overrideState = runtimeOverride.state;
    const runtimeState = runtime.state;
    const actualStateCaughtUp =
      (!['starting', 'stopping'].includes(overrideState) && runtimeState === overrideState) ||
      (overrideState === 'starting' && ['starting', 'running', 'blocked', 'failed'].includes(runtimeState)) ||
      (overrideState === 'stopping' && ['stopping', 'stopped', 'starting', 'failed'].includes(runtimeState));
    if (actualStateCaughtUp) {
      setRuntimeOverride(null);
      if (actionMessage?.startsWith('Runtime ')) {
        setActionMessage(null);
      }
    }
  }, [runtime?.state, runtimeOverride?.state, actionMessage]);

  useEffect(() => {
    const runtimeSettled = runtime && !runtime.busy && !['starting', 'stopping'].includes(runtime.state);
    if (!runtimeOverride && runtimeSettled && actionMessage?.startsWith('Runtime ')) {
      setActionMessage(null);
    }
  }, [runtime?.state, runtime?.busy, runtimeOverride, actionMessage]);

  useEffect(() => {
    if (!qqCredentialStatus || !qqCredentialOverride) {
      return;
    }
    if (qqCredentialStatus.started_at === qqCredentialOverride.started_at) {
      setQqCredentialOverride(null);
    }
  }, [qqCredentialStatus?.state, qqCredentialStatus?.started_at, qqCredentialOverride?.started_at]);

  useEffect(() => {
    const activeStatus = qqCredentialOverride || qqCredentialStatus;
    if (!activeStatus?.running) {
      return;
    }
    setQrImageNonce(Date.now());
    const timer = window.setInterval(() => setQrImageNonce(Date.now()), 2000);
    return () => window.clearInterval(timer);
  }, [qqCredentialOverride?.running, qqCredentialStatus?.running, qqCredentialOverride?.started_at, qqCredentialStatus?.started_at]);

  async function runtimeAction(action: 'start' | 'stop' | 'restart') {
    const pendingState = action === 'stop' || (action === 'restart' && runtime?.running) ? 'stopping' : 'starting';
    const pendingMessage =
      action === 'start' ? 'Runtime 启动中...' : action === 'stop' ? 'Runtime 停止中...' : 'Runtime 重启中...';
    const pendingStatus: RuntimeStatus = {
      ...(runtime || {
        state: 'stopped',
        running: false,
        last_error: null,
        last_started_at: null,
        last_stopped_at: null,
        validation: null,
      }),
      state: pendingState,
      busy: true,
    };
    try {
      setRuntimeOverride(pendingStatus);
      setActionMessage(pendingMessage);
      const nextStatus = await postJson<RuntimeStatus>(`/admin/api/runtime/${action}`, {});
      setRuntimeOverride(nextStatus);
      const isTransition = nextStatus.busy || ['starting', 'stopping'].includes(nextStatus.state);
      setActionMessage(isTransition ? pendingMessage : `Runtime 当前状态：${nextStatus.state}`);
      setActionError(null);
    } catch (err) {
      setRuntimeOverride(null);
      setActionMessage(null);
      setActionError(err instanceof Error ? err.message : String(err));
    }
  }

  async function saveSecrets() {
    try {
      await putJson('/admin/api/secrets', secretUpdates);
      setSecretUpdates({});
      setSecretRefreshNonce(Date.now());
      setActionError(null);
    } catch (err) {
      setActionError(err instanceof Error ? err.message : String(err));
    }
  }

  async function addSecret() {
    const key = newSecretKey.trim();
    if (!/^[A-Z_][A-Z0-9_]*$/.test(key)) {
      setActionError('新增 Secret 名称必须是合法环境变量名，例如 QWEN_API_KEY');
      return;
    }
    if (!newSecretValue) {
      setActionError('新增 Secret 的值不能为空');
      return;
    }
    try {
      await putJson('/admin/api/secrets', { [key]: newSecretValue });
      setNewSecretKey('');
      setNewSecretValue('');
      setSecretRefreshNonce(Date.now());
      setActionError(null);
      setActionMessage(`已保存 ${key}`);
    } catch (err) {
      setActionError(err instanceof Error ? err.message : String(err));
    }
  }

  async function deleteSecret(key: string) {
    const info = secrets?.[key];
    if (info?.required) {
      setActionError(`${key} 是必需项，不能删除`);
      return;
    }
    if (!window.confirm(`删除 ${key}？`)) {
      return;
    }
    try {
      await putJson('/admin/api/secrets', { [key]: null });
      setSecretUpdates((prev) => {
        const next = { ...prev };
        delete next[key];
        return next;
      });
      setSecretRefreshNonce(Date.now());
      setActionError(null);
      setActionMessage(`已删除 ${key}`);
    } catch (err) {
      setActionError(err instanceof Error ? err.message : String(err));
    }
  }

  async function refreshQQMusicCredential() {
    const startedAt = new Date().toISOString();
    setQqCredentialOverride({
      state: 'running',
      running: true,
      message: `正在更新 QQ 音乐凭证，操作时间 ${currentShanghaiTimeText()}`,
      started_at: startedAt,
      finished_at: null,
      success: null,
      credential_file: null,
      legacy_file: null,
      qr_file: null,
    });
    try {
      const nextStatus = await postJson<QQMusicCredentialStatus>('/admin/api/qq-music/credential/refresh', {});
      setQqCredentialOverride(nextStatus);
      setActionError(null);
    } catch (err) {
      setQqCredentialOverride(null);
      setActionError(err instanceof Error ? err.message : String(err));
    }
  }

  function updatePanelDraft(panel: ModelPanelTitle, draft?: Partial<LlmConfigInfo>) {
    setPanelDrafts(previous => ({ ...previous, [panel]: draft }));
    setLlmApplyStatus(previous => previous?.panel === panel ? null : previous);
  }

  async function applyLlmConfig(panel: ModelPanelTitle, patch: LlmConfigPatch) {
    if (!savedConfig) return;
    if (panel === '组件启动') {
      const saved = componentStartupValues(savedConfig.component_startup);
      const current = { ...saved, ...patch.component_startup };
      const changed = Object.fromEntries(
        (['speaking_enabled'] as const)
          .filter(key => current[key] !== saved[key])
          .map(key => [key, current[key]]),
      );
      if (Object.keys(changed).length === 0) {
        updatePanelDraft(panel);
        setLlmApplyStatus({ panel, tone: 'info', message: '组件启动设置未变化，无需写入' });
        return;
      }
      patch = { component_startup: changed };
    }
    const candidate = { ...savedConfig, ...patch,
      component_startup: { ...savedConfig.component_startup, ...patch.component_startup } };
    const errors = candidate.client_interfaces_enabled ? validateClientModelTypes(candidate.client_model_types, candidate.module_bindings) : [];
    if ('call_setup_timeout' in patch) {
      const raw = patch.call_setup_timeout;
      const timeout = Number(raw);
      if (raw === undefined || String(raw).trim() === '' || !Number.isFinite(timeout) || timeout <= 0) {
        errors.push('通话建立总时限必须是正的有限秒数');
      } else {
        patch = { ...patch, call_setup_timeout: timeout };
      }
    }
    if (errors.length) {
      setLlmApplyStatus({ panel, tone: 'error', message: `配置未写入：${errors[0]}` });
      return;
    }
    setApplyingPanel(panel);
    setLlmApplyStatus({ panel, tone: 'info', message: '正在写入配置并校验，必要时会重启 runtime...' });
    try {
      const result = await postJson<{ ok: boolean; config: LlmConfigInfo; validation: RuntimeValidation; restarted: boolean; runtime: RuntimeStatus }>(
        '/admin/api/llm/config/apply', patch,
      );
      if (!result.ok) {
        const error = result.validation.items.find(item => item.status === 'error' && item.scope !== 'world');
        setLlmApplyStatus({ panel, tone: 'error', message: `配置未写入：${error?.message || '核心配置校验失败'}` });
        return;
      }
      setSavedConfig(result.config);
      updatePanelDraft(panel);
      const actual = result.runtime;
      if (actual) setRuntimeOverride(actual);
      const ready = actual?.state === 'running' && actual.running;
      const failed = ['failed', 'blocked'].includes(actual?.state || '');
      const message = ready ? '配置已写入，runtime 当前运行中'
        : failed ? `配置已写入，runtime 当前状态：${actual.state}；请查看配置检查和 last_error`
        : `配置已写入，runtime 当前状态：${actual?.state || '未知'}；尚未确认运行就绪`;
      setLlmApplyStatus({ panel, tone: failed ? 'error' : ready ? 'success' : 'info', message });
    } catch (err) {
      const message = err instanceof Error ? err.message : String(err);
      setLlmApplyStatus({ panel, tone: 'error', message: `配置写入失败：${message}` });
    } finally {
      setApplyingPanel(null);
    }
  }

  const validationItems = validation?.items || runtime?.validation?.items || [];
  const worldDisabled = validation?.world_disabled || runtime?.validation?.world_disabled || [];
  const effectiveRuntime = runtimeOverride || runtime;
  const effectiveQQCredentialStatus = qqCredentialOverride || qqCredentialStatus;
  const secretEntries = Object.entries(secrets || {});
  const runtimeState = effectiveRuntime?.state || '-';
  const runtimeBusy = Boolean(effectiveRuntime?.busy || ['starting', 'stopping'].includes(runtimeState));
  const runtimeDetail = runtimeBusy ? '状态切换中' : effectiveRuntime?.running ? '业务运行中' : '业务未启动';
  const qqCredentialRunning = Boolean(effectiveQQCredentialStatus?.running);
  const qqQrUrl = qqCredentialRunning ? `/admin/api/qq-music/credential/qr?ts=${encodeURIComponent(effectiveQQCredentialStatus?.started_at || '')}&nonce=${qrImageNonce}` : null;

  return (
    <>
      <PageHeader title="服务配置" subtitle="运行时启停、环境变量、资源和模型配置检查" />
      <StatusBar loading={runtimeLoading || secretLoading || validationLoading || qqCredentialLoading || llmLoading} error={runtimeError || secretError || validationError || qqCredentialError || actionError} />
      {actionMessage && <div className="status">{actionMessage}</div>}
      <section className="metric-grid">
        <MetricCard title="Runtime" value={runtimeState} detail={runtimeDetail} />
        <MetricCard title="核心配置" value={validation?.core_ok ? 'OK' : 'BLOCKED'} detail={`${validationItems.filter((item) => item.status === 'error' && item.scope !== 'world').length} errors`} tone={validation?.core_ok ? undefined : 'danger'} />
        <MetricCard title="World 降级" value={formatNumber(worldDisabled.length)} detail="可选任务禁用数" tone={worldDisabled.length ? 'warning' : undefined} />
        <MetricCard title="Secrets" value={formatNumber(Object.values(secrets || {}).filter((item) => item.configured).length)} detail="已配置项" />
      </section>
      <Panel title="运行时控制">
        <div className="action-row">
          <button disabled={runtimeBusy} onClick={() => void runtimeAction('start')}>启动</button>
          <button disabled={runtimeBusy} onClick={() => void runtimeAction('restart')}>重启</button>
          <button disabled={runtimeBusy} onClick={() => void runtimeAction('stop')}>停止</button>
        </div>
        {effectiveRuntime?.last_error && <pre className="error-block">{effectiveRuntime.last_error}</pre>}
      </Panel>
      <Panel title="环境变量 / Secrets">
        <div className="secret-list">
          {secretEntries.map(([key, value]) => (
            <div className="secret-row" key={key}>
              <div>
                <strong>{key}</strong>
                <span>{formatSecretCategory(value)} · {value.configured ? `${value.source || '-'} · ${value.masked}` : '未配置'}</span>
              </div>
              <input
                value={secretUpdates[key] || ''}
                onChange={(event) => setSecretUpdates((prev) => ({ ...prev, [key]: event.target.value }))}
                placeholder="留空则不修改"
                type="password"
              />
              <button className="danger-button" disabled={Boolean(value.required)} onClick={() => void deleteSecret(key)}>删除</button>
            </div>
          ))}
        </div>
        <div className="secret-add-row">
          <input value={newSecretKey} onChange={(event) => setNewSecretKey(event.target.value.toUpperCase())} placeholder="NEW_LLM_API_KEY" />
          <input value={newSecretValue} onChange={(event) => setNewSecretValue(event.target.value)} placeholder="API key" type="password" />
          <button onClick={() => void addSecret()}>新增模型 API Key</button>
        </div>
        <div className="action-row">
          <button onClick={() => void saveSecrets()}>保存 Secrets</button>
        </div>
      </Panel>
      <Panel title="QQ 音乐凭证">
        <div className="qq-credential-row">
          <button disabled={qqCredentialRunning} onClick={() => void refreshQQMusicCredential()}>刷新 QQ 音乐凭证</button>
          <textarea readOnly value={formatQQCredentialStatus(effectiveQQCredentialStatus)} />
        </div>
        {qqQrUrl && (
          <div className="qq-credential-qr-wrap">
            <img className="qq-credential-qr" src={qqQrUrl} alt="QQ 音乐登录二维码" />
          </div>
        )}
      </Panel>
      {modelPanels.map(({ title, Editor, select }) => {
        const draft = savedConfig && { ...savedConfig, ...panelDrafts[title] };
        const applying = applyingPanel === title;
        return (
          <Panel key={title} title={title}>
            <fieldset className="model-panel-fields" disabled={applying}>
              <Editor draft={draft} onChange={next => updatePanelDraft(title, select(next))} />
            </fieldset>
            <div className="action-row">
              <button disabled={!draft || applyingPanel !== null} onClick={() => draft && void applyLlmConfig(title, select(draft))}>
                {applying ? '修改中...' : '修改'}
              </button>
              <button className="secondary-button" disabled={!draft || applying} onClick={() => updatePanelDraft(title)}>
                放弃草稿
              </button>
            </div>
            {llmApplyStatus?.panel === title && (
              <div className={`inline-status ${llmApplyStatus.tone}`}>{llmApplyStatus.message}</div>
            )}
          </Panel>
        );
      })}
      <Panel title="配置检查">
        <ValidationTable rows={validationItems} />
      </Panel>
    </>
  );
}

function LlmInterfacesDraftEditor({
  draft,
  onChange,
}: {
  draft: LlmConfigInfo | null;
  onChange: (draft: LlmConfigInfo) => void;
}) {
  if (!draft) {
    return <div className="empty-state">暂无 LLM 配置</div>;
  }
  const currentDraft = draft;

  function updateInterfaces(kind: InterfaceKind, next: Record<string, LlmInterfaceConfig>) {
    onChange({ ...currentDraft, [kind]: next });
  }

  return (
    <div className="llm-config-editor">
      <InterfaceEditor title="文本模型 Interface" kind="available_llms" rows={currentDraft.available_llms} onChange={updateInterfaces} />
      <InterfaceEditor title="视觉模型 Interface" kind="available_vlms" rows={currentDraft.available_vlms} onChange={updateInterfaces} />
      <InterfaceEditor title="音频模型 Interface" kind="available_audio_models" rows={currentDraft.available_audio_models} onChange={updateInterfaces} />
      <InterfaceEditor title="决策模型 Interface" kind="available_decision_models" rows={currentDraft.available_decision_models ?? {}} onChange={updateInterfaces} />
      <InterfaceEditor title="嵌入模型 Interface" kind="available_embeddings" rows={currentDraft.available_embeddings ?? {}} onChange={updateInterfaces} />
      <InterfaceEditor title="重排模型 Interface" kind="available_rerankers" rows={currentDraft.available_rerankers ?? {}} onChange={updateInterfaces} />
    </div>
  );
}

function ComponentStartupDraftEditor({ draft, onChange }: {
  draft: LlmConfigInfo | null;
  onChange: (draft: LlmConfigInfo) => void;
}) {
  if (!draft) return <div className="empty-state">暂无组件启动配置</div>;
  const values = componentStartupValues(draft.component_startup);
  function update(key: keyof ComponentStartup, value: boolean) {
    onChange({ ...draft!, component_startup: { ...values, [key]: value } });
  }
  return <div className="llm-config-editor">
    <div className="interface-flags">
      <label><input type="checkbox" checked={values.speaking_enabled}
        onChange={event => update('speaking_enabled', event.target.checked)} />启用语音合成（TTS）</label>
    </div>
    <p>语音合成默认开启。关闭语音合成后，文字、表情和演唱仍可使用。</p>
    <p>点击“修改”只保存本面板有变化的开关；运行中的服务将请求重启，请以实际运行时状态确认是否就绪。</p>
  </div>;
}

function RealtimeSpeechDraftEditor({ draft, onChange }: {
  draft: LlmConfigInfo | null;
  onChange: (draft: LlmConfigInfo) => void;
}) {
  if (!draft) return <div className="empty-state">暂无实时音频配置</div>;
  const currentDraft = draft;
  const transport = draft.call_transport;
  const speech = transport.realtime_speech || {};
  function updateSpeech(field: string, value: unknown) {
    onChange({ ...currentDraft, call_transport: { ...transport, realtime_speech: { ...speech, [field]: value } } });
  }
  const limits = [
    ['close_timeout_seconds', '关闭超时（秒）', 5],
    ['cleanup_timeout_seconds', '清理超时（秒）', 2],
    ['write_queue_size', '发送队列容量', 32],
    ['event_queue_size', '事件队列容量', 64],
    ['max_audio_frame_bytes', '单帧音频上限（字节）', 65536],
  ] as const;
  return <div className="llm-config-editor">
    <div className="interface-editor">
      <h3>实时音频模型 Interface（阿里云）</h3>
      <div className="interface-card realtime-fields">
        {[
          ['model', '模型名称'], ['api_key', 'API Key 或 $环境变量名'],
          ['endpoint', 'WebSocket 地址（wss://）'], ['workspace_id', '工作空间 ID'],
        ].map(([key, label]) => <label key={key}>{label}
          <input value={String(speech[key] || '')} onChange={(event) => updateSpeech(key, event.target.value)} />
        </label>)}
      </div>
      <p>连接地址与工作空间 ID 至少填写一项；填写连接地址时优先使用该地址。</p>
    </div>
    <div className="interface-editor">
      <h3>实时音频模型 module（通话会话）</h3>
      <div className="interface-flags">
        <label><input type="checkbox" checked={Boolean(transport.enabled)} onChange={(event) =>
          onChange({ ...currentDraft, call_transport: { ...transport, enabled: event.target.checked } })} />启用通话</label>
        <label><input type="checkbox" checked={Boolean(speech.enabled)} onChange={(event) =>
          updateSpeech('enabled', event.target.checked)} />启用实时音频模型</label>
      </div>
      <p>通话使用上方实时音频接口，需要同时启用两个开关。当前实时音频由服务端执行。</p>
      <label>通话建立总时限（秒）
        <input type="number" min={0.001} step="any" value={String(currentDraft.call_setup_timeout ?? 10)}
          onChange={(event) => onChange({ ...currentDraft, call_setup_timeout: event.target.value })} />
      </label>
      <p>连接、模型就绪、源聊天切换及响铃共用这一总时限；明确连接或鉴权失败会立即结束。
        旧连接和会话初始化超时配置不再限制生产拨号，修改后沿用现有重启流程。</p>
      <div className="interface-card realtime-fields">
        {limits.map(([key, label, defaultValue]) => <label key={key}>{label}
          <input type="number" min={key.endsWith('_seconds') ? 0.001 : 1}
            step={key.endsWith('_seconds') ? 'any' : 1}
            value={Number(speech[key] ?? defaultValue)} onChange={(event) => updateSpeech(key, event.target.valueAsNumber)} />
        </label>)}
      </div>
    </div>
  </div>;
}

function ClientModelTypesDraftEditor({
  draft,
  onChange,
}: {
  draft: LlmConfigInfo | null;
  onChange: (draft: LlmConfigInfo) => void;
}) {
  if (!draft) {
    return <div className="empty-state">暂无客户端模型配置</div>;
  }
  const currentDraft = draft;
  const types = currentDraft.client_model_types || [];

  function updateTypes(next: ClientModelType[]) {
    onChange({ ...currentDraft, client_model_types: next });
  }

  function updateType(index: number, patch: Partial<ClientModelType>) {
    updateTypes(types.map((item, i) => (i === index ? { ...item, ...patch } : item)));
  }

  function addType() {
    updateTypes([
      ...types,
      {
        id: '',
        name: '',
        description: '',
        model_kind: 'llm',
        requires_json: false,
        requires_thinking: false,
      },
    ]);
  }

  function removeType(index: number) {
    updateTypes(types.filter((_, i) => i !== index));
  }

  return (
    <div className="interface-editor">
      <div className="editor-head">
        <h3>用户自填写接口</h3>
        <button onClick={addType}>新增类型</button>
      </div>
      <label><input type="checkbox" checked={currentDraft.client_interfaces_enabled ?? true}
        onChange={event => onChange({ ...currentDraft, client_interfaces_enabled: event.target.checked })} />允许用户填写并使用自己的模型接口</label>
      <p>启用后，客户端可按下列需求类型填写接口；只有在 Module 中绑定了用户接口类型的文本、视觉和音频模块才会委托客户端执行。嵌入和决策模型始终使用服务端接口。</p>
      <p>关闭后不向客户端提供填写类型，所有模块使用服务端接口；已有类型及绑定保留，再次开启可恢复。关闭前请确保服务端接口具有有效密钥。</p>
      {types.map((typeItem, tIndex) => (
        <div className="interface-card" key={`type-${tIndex}`}>
          <div className="client-type-row">
            <input
              value={typeItem.id}
              onChange={(event) => updateType(tIndex, { id: event.target.value })}
              placeholder="稳定 ID，例如 main_chat"
            />
            <input
              value={typeItem.name}
              onChange={(event) => updateType(tIndex, { name: event.target.value })}
              placeholder="客户端显示名称"
            />
            <input
              value={typeItem.description || ''}
              onChange={(event) =>
                updateType(tIndex, { description: event.target.value })
              }
              placeholder="填写说明（可选）"
            />
            <button className="danger-button" onClick={() => removeType(tIndex)}>
              删除类型
            </button>
          </div>
          <div className="interface-flags">
            <label>
              模型类型
              <select
                value={typeItem.model_kind}
                onChange={(event) =>
                  updateType(tIndex, { model_kind: event.target.value as ModelKind })
                }
              >
                <option value="llm">LLM</option>
                <option value="vlm">VLM</option>
                <option value="audio">音频模型</option>
              </select>
            </label>
            <label>
              <input
                type="checkbox"
                checked={Boolean(typeItem.requires_json)}
                onChange={(event) => updateType(tIndex, { requires_json: event.target.checked })}
              />
              要求 JSON 输出
            </label>
            <label>
              <input
                type="checkbox"
                checked={Boolean(typeItem.requires_thinking)}
                onChange={(event) => updateType(tIndex, { requires_thinking: event.target.checked })}
              />
              要求 thinking
            </label>
          </div>
        </div>
      ))}
      {types.length === 0 && (
        <div className="empty-state">
          暂无客户端模型需求，请新增至少一个类型
        </div>
      )}
    </div>
  );
}

function LlmModuleBindingDraftEditor({
  draft,
  onChange,
}: {
  draft: LlmConfigInfo | null;
  onChange: (draft: LlmConfigInfo) => void;
}) {
  if (!draft) {
    return <div className="empty-state">暂无模块绑定</div>;
  }
  const currentDraft = draft;
  const llmNames = Object.keys(currentDraft.available_llms);
  const vlmNames = Object.keys(currentDraft.available_vlms);
  const audioNames = Object.keys(currentDraft.available_audio_models);

  function updateBindings(next: ModuleBinding[]) {
    onChange({ ...currentDraft, module_bindings: next });
  }

  return (
    <div className="llm-config-editor">
      <ModuleBindingEditor
        bindings={currentDraft.module_bindings}
        llmNames={llmNames}
        vlmNames={vlmNames}
        audioNames={audioNames}
        serverNames={{
          embedding: Object.keys(currentDraft.available_embeddings ?? {}),
          rerank: Object.keys(currentDraft.available_rerankers ?? {}),
          decision: Object.keys(currentDraft.available_decision_models ?? {}),
        }}
        clientTypes={currentDraft.client_model_types}
        clientEnabled={currentDraft.client_interfaces_enabled ?? true}
        onChange={updateBindings}
      />
    </div>
  );
}

function ModuleBindingEditor({
  bindings,
  llmNames,
  vlmNames,
  audioNames,
  serverNames,
  clientTypes,
  clientEnabled,
  onChange,
}: {
  bindings: ModuleBinding[];
  llmNames: string[];
  vlmNames: string[];
  audioNames: string[];
  serverNames: Record<ServerModelKind, string[]>;
  clientTypes: ClientModelType[];
  clientEnabled: boolean;
  onChange: (bindings: ModuleBinding[]) => void;
}) {
  function updateBinding(index: number, patch: Partial<ModuleBinding>) {
    onChange(bindings.map((binding, current) => current === index ? { ...binding, ...patch } : binding));
  }

  function updateParams(index: number, value: string) {
    try {
      updateBinding(index, { params: value.trim() ? JSON.parse(value) : {}, params_text: undefined });
    } catch {
      updateBinding(index, { params_text: value });
    }
  }

  return (
    <div className="module-binding-editor">
      <h3>模型模块绑定</h3>
      <div className="module-binding-table">
      <table>
        <thead>
          <tr>
            <th>模型类别</th>
            <th>模块路径</th>
            <th>提示模板</th>
            <th>接口</th>
            <th>思考</th>
            <th>JSON</th>
            <th>客户端委托（按类型）</th>
            <th>调用参数</th>
          </tr>
        </thead>
        <tbody>
          {bindings.map((binding, index) => {
            const serverOnly = binding.kind in serverNames;
            const names = { llm: llmNames, vlm: vlmNames, audio: audioNames, ...serverNames }[binding.kind];
            const clientTypeNames = clientTypes.filter((item) => item.model_kind === binding.kind).map((item) => item.id);
            const options = names.includes(binding.interface_name) ? names : [binding.interface_name, ...names].filter(Boolean);
            return (
              <tr key={`${binding.kind}-${binding.path}`}>
                <td className="module-kind-cell">{binding.kind.toUpperCase()}</td>
                <td className="mono module-path-cell">{binding.path}</td>
                <td className="module-prompt-cell">{binding.prompt_name || '-'}</td>
                <td>
                  <select value={binding.interface_name} onChange={(event) => updateBinding(index, { interface_name: event.target.value })}>
                    {options.map((name) => <option key={name} value={name}>{name}</option>)}
                  </select>
                </td>
                <td className="module-check-cell">
                  {serverOnly ? '—' : <input
                    type="checkbox"
                    disabled={binding.kind === 'audio'}
                    checked={Boolean(binding.enable_thinking)}
                    onChange={(event) => updateBinding(index, { enable_thinking: event.target.checked })}
                  />}
                </td>
                <td className="module-check-cell">
                  {serverOnly ? '—' : <input
                    type="checkbox"
                    checked={Boolean(binding.use_json)}
                    onChange={(event) => updateBinding(index, { use_json: event.target.checked })}
                  />}
                </td>
                <td>
                  {serverOnly ? '不适用' : <select disabled={!clientEnabled}
                    value={binding.client_model_type || ''}
                    onChange={(event) =>
                      updateBinding(index, { client_model_type: event.target.value })
                    }
                  >
                    <option value="">不委托</option>
                    {clientTypeNames.map((name) => (
                      <option key={name} value={name}>
                        {name}
                      </option>
                    ))}
                  </select>}
                </td>
                <td className="module-params-cell">
                  {serverOnly ? '—' : <textarea
                    className={binding.params_text !== undefined ? 'json-invalid' : undefined}
                    value={binding.params_text ?? JSON.stringify(binding.params || {}, null, 2)}
                    onChange={(event) => updateParams(index, event.target.value)}
                    placeholder='{"temperature": 0.7}'
                  />}
                </td>
              </tr>
            );
          })}
          {bindings.length === 0 && (
            <tr>
              <td colSpan={8} className="empty-state">暂无模块绑定</td>
            </tr>
          )}
        </tbody>
      </table>
      </div>
    </div>
  );
}

function ValidationTable({ rows }: { rows: ValidationItem[] }) {
  return (
    <table>
      <thead>
        <tr>
          <th>Scope</th>
          <th>Name</th>
          <th>Status</th>
          <th>Message</th>
        </tr>
      </thead>
      <tbody>
        {rows.map((row, index) => (
          <tr key={`${row.name}-${index}`}>
            <td>{row.scope}</td>
            <td>{row.name}</td>
            <td><span className={`pill ${row.status === 'ok' ? 'success' : row.status === 'disabled' ? 'warning' : 'error'}`}>{row.status}</span></td>
            <td>{row.message}</td>
          </tr>
        ))}
        {rows.length === 0 && (
          <tr>
            <td colSpan={4} className="empty-state">暂无检查结果</td>
          </tr>
        )}
      </tbody>
    </table>
  );
}

function LogsPage() {
  const { data, error, loading } = usePolling<LogEvent[]>('/admin/api/logs?limit=200&min_level=WARNING');
  return (
    <>
      <PageHeader title="异常日志" subtitle="Warning/Error/Critical 事件集中查看" />
      <StatusBar loading={loading} error={error} />
      <Panel title="日志列表">
        <LogTable rows={data || []} />
      </Panel>
    </>
  );
}

function StatusBar({ loading, error }: { loading: boolean; error: string | null }) {
  if (loading) {
    return <div className="status">加载中...</div>;
  }
  if (error) {
    return <div className="status error">请求失败：{error}</div>;
  }
  return null;
}

function MetricCard({ title, value, detail, tone }: { title: string; value: string; detail: string; tone?: 'warning' | 'danger' }) {
  return (
    <div className={`metric-card ${tone || ''}`}>
      <div className="metric-title">{title}</div>
      <div className="metric-value">{value}</div>
      <div className="metric-detail">{detail}</div>
    </div>
  );
}

function Panel({ title, children, className }: { title: string; children: React.ReactNode; className?: string }) {
  return (
    <section className={`panel ${className || ''}`}>
      <h2>{title}</h2>
      <div className="panel-content">{children}</div>
    </section>
  );
}

function ReadBlock({ title, value }: { title: string; value?: string }) {
  return (
    <div className="read-block">
      <div className="read-block-title">{title}</div>
      <pre>{value || '-'}</pre>
    </div>
  );
}

function LogTable({ rows, compact = false }: { rows: LogEvent[]; compact?: boolean }) {
  return (
    <table>
      <thead>
        <tr>
          <th>Level</th>
          <th>Logger</th>
          <th>Message</th>
          {!compact && <th>Time</th>}
        </tr>
      </thead>
      <tbody>
        {rows.map((row) => (
          <tr key={row.id}>
            <td><span className={`pill ${row.level.toLowerCase()}`}>{row.level}</span></td>
            <td>{row.logger_name}</td>
            <td>{row.message}</td>
            {!compact && <td>{formatShanghaiTime(row.ts)}</td>}
          </tr>
        ))}
      </tbody>
    </table>
  );
}

createRoot(document.getElementById('root')!).render(<AdminGate />);
