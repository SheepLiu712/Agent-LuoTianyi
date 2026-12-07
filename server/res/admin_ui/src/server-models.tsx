/** 仅服务端调用的模型不使用聊天参数或客户端委托。 */
export type ServerModelKind = 'embedding';
export type ServerInterface = Record<string, unknown>;

export function ServerModelEditor({ kind, rows, onChange }: {
  kind: ServerModelKind;
  rows: Record<string, ServerInterface>;
  onChange: (rows: Record<string, ServerInterface>) => void;
}) {
  const defaults: ServerInterface = {
    api_type: 'siliconflow', model: '', api_key: '', base_url: '',
    connect_timeout_seconds: 5, read_timeout_seconds: 10,
    request_timeout_seconds: 10, total_timeout_seconds: 30, max_attempts: 3,
  };
  function update(name: string, field: string, value: unknown) {
    onChange({ ...rows, [name]: { ...rows[name], [field]: value } });
  }
  function add() {
    let index = 1;
    while (`${kind}_${index}` in rows) index += 1;
    onChange({ ...rows, [`${kind}_${index}`]: { ...defaults } });
  }
  function rename(name: string, nextName: string) {
    const next = nextName.trim();
    if (!next || next === name) return;
    if (next in rows) { window.alert('接口名称已存在'); return; }
    const updated = { ...rows, [next]: rows[name] };
    delete updated[name];
    onChange(updated);
  }
  return <section className="interface-editor">
    <div className="editor-head"><h3>嵌入模型接口</h3><button onClick={add}>新增</button></div>
    <p>修改嵌入模型后，已有记忆索引可能不兼容。请停用相关读写并显式重建索引；保存配置不会自动重建。</p>
    {Object.entries(rows).map(([name, row]) => <div className="interface-card" key={name}>
      <label>接口名称<input defaultValue={name} onBlur={event => rename(name, event.target.value)} /></label>
      {['api_type', 'model', 'api_key', 'base_url'].map(field => <label key={field}>
        {{ api_type: '接口类型', model: '模型名', api_key: '密钥引用（如 $QWEN_API_KEY）', base_url: '基础地址（base_url）' }[field]}
        <input value={String(row[field] ?? '')} onChange={event => update(name, field, event.target.value)} />
      </label>)}
      {['connect_timeout_seconds', 'read_timeout_seconds', 'request_timeout_seconds', 'total_timeout_seconds', 'max_attempts'].map(field => <label key={field}>
        {{ connect_timeout_seconds: '连接超时（秒）', read_timeout_seconds: '读取超时（秒）', request_timeout_seconds: '单次请求超时（秒）', total_timeout_seconds: '总超时（秒）', max_attempts: '最大尝试次数' }[field]}
        <input type="number" min={field === 'max_attempts' ? 1 : 0.001} max={field === 'max_attempts' ? 5 : undefined}
          step={field === 'max_attempts' ? 1 : 'any'} value={Number(row[field] ?? defaults[field])}
          onChange={event => update(name, field, event.target.valueAsNumber)} />
      </label>)}
      <button className="danger-button" onClick={() => { const next = { ...rows }; delete next[name]; onChange(next); }}>删除</button>
    </div>)}
    {Object.keys(rows).length === 0 && <div className="empty-state">暂无配置</div>}
  </section>;
}
