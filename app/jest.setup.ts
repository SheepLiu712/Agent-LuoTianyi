// Jest setup: define React Native globals
(globalThis as any).__DEV__ = false;
jest.mock('./modules/call-audio/src/CallAudioModule', () => ({ __esModule: true, default: null }));
(globalThis as any).IS_REACT_ACT_ENVIRONMENT = true;
(globalThis as any).requestAnimationFrame = (cb: FrameRequestCallback) =>
  setTimeout(cb, 0);

// 全局 mock expo-secure-store（原生模块为 ESM，Jest 无法直接解析）。
// 测试文件内的 jest.mock 优先级更高，会覆盖此默认实现（如 llm_settings.test.tsx）。
jest.mock('expo-secure-store', () => ({
  getItemAsync: jest.fn(async () => null),
  setItemAsync: jest.fn(async () => {}),
  deleteItemAsync: jest.fn(async () => {}),
}));

// Substitute only the native entropy source; callers still receive real UUIDs.
jest.mock('expo-crypto', () => ({ randomUUID: () => jest.requireActual('node:crypto').randomUUID(),
  CryptoDigestAlgorithm:{SHA256:'sha256'},
  digestStringAsync:async (_algorithm:string,value:string)=>jest.requireActual('node:crypto').createHash('sha256').update(value).digest('hex'),
}));
// 原生桥替换为 Node SQLite；缓存测试执行真实 SQL 与事务。
jest.mock('expo-sqlite', () => {
  const { DatabaseSync } = jest.requireActual('node:sqlite');
  const databases = new Map<string, any>();
  return {openDatabaseSync: (name:string, _options:unknown, directory:string) => {
    const key=directory+name;
    if(!databases.has(key))databases.set(key,new DatabaseSync(':memory:'));
    const db=databases.get(key);
    return {execSync:(sql:string)=>db.exec(sql),runSync:(sql:string,...args:any[])=>db.prepare(sql).run(...args),
      getFirstSync:(sql:string,...args:any[])=>db.prepare(sql).get(...args)??null,
      getAllSync:(sql:string,...args:any[])=>db.prepare(sql).all(...args),
      withTransactionSync:(work:()=>void)=>{db.exec('BEGIN');try{work();db.exec('COMMIT');}catch(error){db.exec('ROLLBACK');throw error;}}};
  }};
});
