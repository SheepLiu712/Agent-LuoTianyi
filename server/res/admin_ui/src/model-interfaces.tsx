/** 各模型共用接口字段；差异参数按实际供应商能力展示。 */
export type ServerModelKind = 'embedding' | 'rerank' | 'decision';
export type InterfaceKind = 'available_llms' | 'available_vlms' | 'available_audio_models' | 'available_embeddings' | 'available_rerankers' | 'available_decision_models';
type InterfaceConfig = Record<string, unknown>;

const numericLabels: Record<string, string> = {
  connect_timeout_seconds: '连接超时（秒）', read_timeout_seconds: '读取超时（秒）',
  request_timeout_seconds: '单次请求超时（秒）', total_timeout_seconds: '总超时（秒）',
  timeout_seconds: '调用超时（秒）', max_attempts: '最大尝试次数', max_tokens: '最大输出 token 数', temperature: '温度',
};

export function InterfaceEditor({ title, kind, rows, onChange }: {
  title: string;
  kind: InterfaceKind;
  rows: Record<string, InterfaceConfig>;
  onChange: (kind: InterfaceKind, rows: Record<string, InterfaceConfig>) => void;
}) {
  const embedding = kind === 'available_embeddings';
  const decision = kind === 'available_decision_models';
  const rerank = kind === 'available_rerankers';
  const usesEndpoint = decision || rerank;
  const addressField = usesEndpoint ? 'endpoint' : 'base_url';
  const audio = kind === 'available_audio_models';
  const chat = !embedding && !audio && !usesEndpoint;
  const defaults: InterfaceConfig = embedding ? {
    api_type: 'siliconflow', model: '', api_key: '', base_url: '',
    connect_timeout_seconds: 5, read_timeout_seconds: 10,
    request_timeout_seconds: 10, total_timeout_seconds: 30, max_attempts: 3,
  } : usesEndpoint ? {
    api_type: rerank ? 'bailian' : 'bailian-systemone',
    model: rerank ? '' : 'decision-model', api_key: '', endpoint: '', timeout_seconds: 30,
  } : audio ? {
    api_type: 'openai', model: '', api_key: '', base_url: '', max_tokens: 2048, temperature: 0.1,
  } : {
    api_type: 'openai', model: '', api_key: '', base_url: '',
    can_enable_thinking: false, can_use_json: false, default_params: {},
  };
  function update(name: string, field: string, value: unknown) {
    onChange(kind, { ...rows, [name]: { ...rows[name], [field]: value } });
  }
  function add() {
    const prefix = { available_llms: 'llm', available_vlms: 'vlm', available_audio_models: 'audio', available_embeddings: 'embedding', available_rerankers: 'rerank', available_decision_models: 'decision' }[kind];
    let index = 1;
    while (`${prefix}_${index}` in rows) index += 1;
    onChange(kind, { ...rows, [`${prefix}_${index}`]: { ...defaults } });
  }
  function rename(name: string, nextName: string) {
    const next = nextName.trim();
    if (!next || next === name) return;
    if (next in rows) { window.alert('接口名称已存在'); return; }
    const updated = { ...rows, [next]: rows[name] };
    delete updated[name];
    onChange(kind, updated);
  }
  function updateParams(name: string, text: string) {
    const item = { ...rows[name] };
    try {
      const parsed: unknown = text.trim() ? JSON.parse(text) : {};
      if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) throw new Error('参数必须是对象');
      item.default_params = parsed;
      delete item.default_params_text;
    } catch { item.default_params_text = text; }
    onChange(kind, { ...rows, [name]: item });
  }
  const numericFields = embedding ? ['connect_timeout_seconds', 'read_timeout_seconds', 'request_timeout_seconds', 'total_timeout_seconds', 'max_attempts'] : usesEndpoint ? ['timeout_seconds'] : audio ? ['max_tokens', 'temperature'] : [];
  return <section className="interface-editor">
    <div className="editor-head"><h3>{title}</h3><button onClick={add}>新增</button></div>
    {decision && <p>填写包含业务空间及地域的完整 HTTPS 地址，路径为 /compatible-mode/v1/systemone；无需另填业务空间 ID。此模型仅在服务端调用。</p>}
    {embedding && <p>修改嵌入模型后，已有记忆索引可能不兼容。请停用相关读写并显式重建索引；保存配置不会自动重建。</p>}
    {Object.entries(rows).map(([name, row]) => <div className="interface-card" key={name}>
      <label>接口名称<input defaultValue={name} onBlur={event => rename(name, event.target.value)} /></label>
      {['api_type', 'model', 'api_key', addressField].map(field => <label key={field}>
        {{ api_type: '接口类型', model: '模型名', api_key: '密钥引用（如 $QWEN_API_KEY）', base_url: '请求地址（base_url，基础地址）', endpoint: '请求地址（endpoint，完整端点）' }[field]}
        <input value={String(row[field] ?? '')} onChange={event => update(name, field, event.target.value)} />
      </label>)}
      {numericFields.map(field => <label key={field}>{numericLabels[field]}
        <input type="number" min={field === 'temperature' ? undefined : field === 'max_attempts' || field === 'max_tokens' ? 1 : 0.001}
          max={field === 'max_attempts' ? 5 : undefined} step={field === 'max_attempts' || field === 'max_tokens' ? 1 : 'any'}
          value={Number(row[field] ?? defaults[field])} onChange={event => update(name, field, event.target.valueAsNumber)} />
      </label>)}
      {chat && <>
        <div className="interface-flags">
          <label><input type="checkbox" checked={!!row.can_enable_thinking} onChange={event => update(name, 'can_enable_thinking', event.target.checked)} />支持思考模式</label>
          <label><input type="checkbox" checked={!!row.can_use_json} onChange={event => update(name, 'can_use_json', event.target.checked)} />支持 JSON 输出</label>
        </div>
        <label>默认调用参数（JSON 对象）<textarea value={String(row.default_params_text ?? JSON.stringify(row.default_params ?? {}, null, 2))}
          onChange={event => updateParams(name, event.target.value)} /></label>
      </>}
      <button className="danger-button" onClick={() => { const next = { ...rows }; delete next[name]; onChange(kind, next); }}>删除</button>
    </div>)}
    {Object.keys(rows).length === 0 && <div className="empty-state">暂无配置</div>}
  </section>;
}
