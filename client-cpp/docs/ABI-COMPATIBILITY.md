# 模块 ABI 兼容性规范

当前模块 ABI 版本为 **5**（`AGENTLUO_MODULE_ABI_VERSION` / `kModuleAbiVersion`），公共契约版本为 **5.0**（`kPublicContractMajor` / `kPublicContractMinor`）。内核公共头文件统一位于 `src/kernel/include/agentluo/kernel/`，业务契约头文件统一位于 `src/contracts/include/agentluo/contracts/`，不再保留旧路径转发头。

## 1. 动态加载与静态链接 ABI 门禁

| 宿主 / 内核 | 模块产物 | 结果与边界 |
| --- | --- | --- |
| ABI 5 | 导出版本与宿主不同 | API version 检查直接拒载，先于指纹检查与 factory 调用 |
| ABI 5 | ABI 5，指纹完全相同，manifest ID/API 正确 | 通过 ABI 门禁；继续执行依赖拓扑与生命周期检查 |
| ABI 5 | ABI 5，指纹不同或为空 | fingerprint 检查直接拒载，先于 factory 调用 |
| ABI 5 | ABI 5，指纹相同，manifest ID 或 API 错误 | factory 创建后、init 前拒载并销毁实例 |
| 静态同源构建 | 宿主、内核与全部模块统一重编 | 工厂使用当前 manifest 默认 ABI；不执行 DSO 导出版本/指纹检查，仍校验 manifest |

- **内核指纹**：以 `abi=5;cpp=` 开头，编译期编码 C++ 标准、指针位宽、内核关键类型布局与标准库 ABI 标志。
- **契约指纹**：业务模块通过 `AGENTLUO_EXPORT_CONTRACT_MODULE` 额外导出 `agentluo_contracts_abi_fingerprint()`；宿主注入 `validate_contracts_abi`，在创建模块实例前核对 `contract=5.0`、`sizeof(Json)` 与 JSON 库版本。
- **强制整套发布**：**ABI_IMPACT: YES，严禁跨版本或跨工具链混装。** 动态部署须整套重编并替换 `agentluo-cpp`、`libagentluo_kernel.so`、全部模块与第三方插件；静态部署须整体重新链接。
- **与线上协议独立**：公共契约不兼容变更同步提升契约 major 与模块 ABI，兼容扩展提升 minor（指纹始终要求完全一致）。模块 ABI 仅约束 C++ DSO 二进制兼容，与 `agentluo.*.v1` 服务/事件 ID 及 `call.v1` 网络协议相互独立。

## 2. 运行时契约与生命周期不变量

- **`ModuleContext` 与路径注入**：接收不透明 `ModuleConfig`、`OwnerDispatcher` 与显式 `RuntimePaths`（不再暴露 `ModuleManager*`）。宿主通过 `set_owner_wake_callback` 唤醒空闲主循环。
- **错误状态语义**：加载、卸载与热替换统一返回 `ModuleResult`；`ModuleManager::last_error_code()` 保存实例级共享快照（跨线程可读，后写覆盖前写，不与错误文本绑定为原子快照）；`last_error()` 仅限 owner 线程读取，非 owner 线程调用抛出 `std::logic_error`。
- **`OwnerDispatcher` 调度边界**：
  - 仅允许使用绑定的 `ResourceIdentity` 提交任务，共享 1024 容量上限队列，不暴露模块管理能力。
  - 实例停止时，绑定该实例的排队任务自动失效；`unload_all()` 取消当前批次尚未开始的任务并在队列锁外销毁被取消的捕获对象，随后安全回收 DSO；`ModuleManager` 销毁时在队列锁内标记 `Closed` 并摘除队列，在锁外释放捕获。
- **`KernelControlProvider` 调度与关闭边界**：
  - `IKernelControlService` 通过 `KernelControlOptions::request_alive` 在请求从 `Queued` 进入 `Running` 前检测取消；已进入 `Running` 的操作不可撤销。
  - 仅受控交接入口（如 `ui_shell` 授权的 `submit_observed()` 与专用 `UnloadUi`）可间接重启或卸载 UI；直接自卸载/自重载仍被拒绝。
  - 禁止在 `started`、`completed` 或宿主触发的 observer 析构上下文内同步重入 `KernelControlProvider::shutdown()`（同步重入将抛出 `std::logic_error`）；宿主销毁前必须在外部线程完成 `shutdown()`，并早于 `ModuleManager` 析构。
- **OOM 清理边界**：`dispose() noexcept` 在进入 `ResourceScope` 构造资源身份时涉及字符串拷贝，极端 `std::bad_alloc` 会触发 `noexcept` 终止，因此不宣称任意 OOM 故障下清理路径零终止。

## 3. 自动化回归入口

- **动态 ABI 拒载测试**：[tests/unit/test_kernel_abi.cpp](../tests/unit/test_kernel_abi.cpp)（CTest `kernel_abi`）与 [tests/integration/test_kernel_modules.cpp](../tests/integration/test_kernel_modules.cpp)（CTest `kernel_modules`）。错误版本、错误指纹、错误 manifest 与错误契约夹具统一由 [tests/fixtures/modules/mod_dummy_bad_abi/module.cpp](../tests/fixtures/modules/mod_dummy_bad_abi/module.cpp) 在动态模式开启 `AGENTLUO_BUILD_TESTS` 或 `AGENTLUO_BUILD_EXAMPLES` 时生成，验证拒载后的模块/服务清理与 `dlclose`。
- **静态工厂与生命周期校验**：[tests/integration/test_static_profile_smoke.cpp](../tests/integration/test_static_profile_smoke.cpp)（CTest `static_profile_smoke`）在 `AGENTLUO_DYNAMIC_MODULES=OFF` 下核对实际注册的生产业务工厂集合与 `ENABLE_MOD_*` 完全一致，并执行 Profile 启停、tick 与服务注销验证。

## 4. 版本演进摘要

| 模块 ABI | 公共契约 | 关键里程碑 |
| --- | --- | --- |
| 5 | 5.0 | 清理上线前旧版本兼容接口、转发重载与历史迁移路径，同步提升主版本 |
| 4 | 4.0 | Stage 1–6 微内核零第三方依赖化、契约头拆分、`ModuleContext` 移除 `ModuleManager` 暴露、`src/host` → `src/runtime` 与 `IUiActionService` 落地 |
| 3 | 3.0–3.3 | 历史原型期（已全部移除，不提供向后兼容） |
