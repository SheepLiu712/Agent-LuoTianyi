# Godot 客户端自动化测试

本目录使用 GDScript `SceneTree` 脚本和 Python runner，不引入 GUT、GdUnit 或其他测试框架。面向 Windows x64、仓库锁定的 Godot 4.7.1 standard；Python runner 只使用标准库，contract 夹具额外依赖 `cryptography`。

## 分层与 PR 门禁

| 层级 | 入口或分组 | 检查范围 | 当前脚本数 |
| --- | --- | --- | ---: |
| L0 | `scripts/check.ps1 -ImportOnly` | 静态解析与资源导入，发现脚本、依赖或资源加载错误 | 不计入行为用例 |
| L1 | `unit` | 纯逻辑、地址与路径规则、可靠发件箱、时间与协议数据 | 12 |
| L2 | `storage` | SQLite 数据库结构、迁移、账号隔离、头像保存、消息与媒体缓存 | 11 |
| L3 | `session` | 发送前持久化、回执、回复节奏、音频错误、导出重连、历史补取与模型流 | 11 |
| L4 | `contract` | 本机 HTTP、WebSocket、SSE、TLS 与认证契约 | 6 |
| L5 | `scenes` | 场景实例化、设置页、主题资源与离线预览启动 | 5 |

当前基线为 **45 例（12 / 11 / 11 / 6 / 5）**；耗时随机器与导入缓存变化，不是性能门槛。runner 按测试脚本计数，脚本内可以包含多个断言。

PR 门禁只覆盖 L0–L5。CI 先完成冷导入，再运行 `check.ps1 -SkipImport -Group all`，避免重复导入。L6 的 GPU 截图回归、导出 EXE 启动、真实 FastAPI E2E、真实账号和付费模型验证均不进入 PR 门禁。L5 的 headless 通过不能替代这些验证。

## 本地运行

首次运行先准备 Godot 4.7.1 standard 和 Python（CI 使用 Python 3.12）。在客户端目录运行 `python -m pip install -r requirements-dev.txt`，安装协议测试与脚本复杂度检查依赖；安装依赖属于环境准备，测试执行期间不下载包、不访问外网。

在仓库根目录运行完整检查，包含导入与 L1–L5：

```powershell
client-godot/scripts/check.ps1 -Godot D:\godot\godot4.7.1\godot.exe -Group all
```

以下命令都在 `client-godot` 目录运行。仅执行行为测试时，先确保工程已完成导入：

```powershell
python tests/run_tests.py --godot D:\godot\godot4.7.1\godot.exe --group all
python tests/run_tests.py --godot D:\godot\godot4.7.1\godot.exe --group unit
```

`--godot <exe>` 必填，替换为本机实际引擎路径。`--group` 可选 `unit`、`storage`、`session`、`contract`、`scenes`、`all`，默认 `all`；每组发现其目录下的全部 `.gd` 文件。

运行单个脚本（`--script` 优先于分组选择）：

```powershell
python tests/run_tests.py --godot D:\godot\godot4.7.1\godot.exe --script res://tests/session/test_reply_pacing.gd
```

runner 自检故意执行失败用例，应得到非 0 退出码：

```powershell
python tests/run_tests.py --godot D:\godot\godot4.7.1\godot.exe --self-check
$LASTEXITCODE
```

正确结果包含 `FAIL self_check_fail:`、`SELF-CHECK OK: failure detected`，退出码为 **1**。这里非 0 才是正确行为；退出码 2 表示自检机制异常，不能把任意失败都当作自检通过。

输出 JUnit XML：

```powershell
python tests/run_tests.py --godot D:\godot\godot4.7.1\godot.exe --group all --junit-xml artifacts/test-results.xml
```

`artifacts/test-results.xml` 是运行后生成的报告，直接调用 Python 时需显式传 `--junit-xml`；`check.ps1` 默认写入该位置，可用 `-JUnitXml` 指定其他位置。每次运行的脚本日志和夹具日志保留在 `artifacts/logs/` 下独立的时间戳目录；包装脚本另存 `check-*.log`。

仅执行导入阶段，以及复用已导入工程的 CI 用法：

```powershell
.\scripts\check.ps1 -Godot D:\godot\godot4.7.1\godot.exe -ImportOnly
.\scripts\check.ps1 -Godot D:\godot\godot4.7.1\godot.exe -SkipImport -Group all
```

`-ImportOnly` 调用构建脚本的导入分支，不导出发布包；它不删除已有导入缓存。真正的冷导入应在全新检出、尚无导入缓存的工程运行。已有缓存时不要把这条命令描述成“清空缓存”。`-SkipImport` 只适用于前一步已成功导入的工程。

runner 默认单脚本超时 60 秒、整次运行预算 180 秒，可通过 `--timeout` 和 `--app-timeout` 调整。`check.ps1 -Timeout` 对应单脚本预算；夹具启动还受最多 20 秒等待限制。超时会尝试终止子进程并判失败，清理与报告写入可能让实际总耗时略超预算。`--verbose` 可显示成功脚本的原始日志。

## 隔离与成功判定

每次 runner 运行创建独立的临时 `APPDATA` 和 `LOCALAPPDATA`，该次运行的各个 Godot 子进程共享这两个目录，结束后删除。用例自己的文件通过 harness 的 `_temp_dir()` 创建并登记清理；夹具证书和状态文件也放在系统临时目录。测试数据不得使用开发者真实账号、聊天记录或密钥。日志与 JUnit 是显式保留的构建产物，位于上述 `artifacts/` 目录。

所有测试网络请求只允许访问 `127.0.0.1`，不得连接真实服务端、真实账号或付费模型。当前 runner 配置本机夹具地址，但不是操作系统网络沙箱；新增用例仍须核对请求目标。不得把外部地址写入测试以绕过此约束。

每个脚本必须同时满足三项才通过：

1. Godot 进程退出码为 0。
2. 日志至少有一行以 `PASS <case>` 开头。
3. 日志没有 `FAIL `、`SCRIPT ERROR`、`Parse Error`、`ERROR:`。

发现 0 个用例同样判失败。成功脚本汇总为 `RESULT ... status=PASS`；末尾 `TOTAL cases=45 pass=45 fail=0` 表示当前全量基线通过。不能只看进程正常退出或最后一条 PASS。

## contract 夹具与环境变量

运行 contract 组或其中的单个脚本时，runner 自动启动 `tests/fixtures/server.py --port 0`，等待证书路径与就绪消息，再注入地址；无需手动选择端口。夹具使用临时 CA 和证书，覆盖受信任与不受信任的 TLS，不启动生产 FastAPI 服务端。

夹具标准输出格式（尖括号表示本次动态值）：

```text
CA=<临时 CA 文件绝对路径>
READY http=<端口> ws=<端口> tls=<端口> untrusted_tls=<端口>
```

HTTP 与 WebSocket 共用第一个监听端口。runner 将就绪消息转换为：

| 变量 | 本次运行的值 |
| --- | --- |
| `GODOT_TEST_SERVER` | `http://127.0.0.1:<http 端口>` |
| `GODOT_TEST_WS_SERVER` | `ws://127.0.0.1:<ws 端口>` |
| `GODOT_TEST_TLS_SERVER` | `https://127.0.0.1:<tls 端口>` |
| `GODOT_TEST_TLS_CA` | 临时 CA 文件的绝对路径 |
| `GODOT_TEST_TLS_UNTRUSTED_SERVER` | `https://127.0.0.1:<untrusted_tls 端口>` |

夹具正常结束时由 runner 关闭标准输入并回收进程，生成的证书随临时目录清理。夹具异常退出或就绪超时会使相关 contract 用例失败。

nightly 复用真实服务端是 **L6 待办**：目标是将 `GODOT_TEST_SERVER` 指向本机 `127.0.0.1` 上运行的真实 FastAPI 测试实例，并跳过夹具启动。**当前 runner 没有“跳过夹具”开关**，进入 contract 组时会自行启动夹具并覆盖继承的地址，仅设置该变量还不能复用真实服务端。后续需新增明确的外部测试实例模式，并处理 WS/TLS 地址、测试账号隔离和数据清理。现有 contract 用例还使用夹具控制接口，不能直接对生产服务端运行。

## 新增用例

按行为归属选择分组，一个文件对应 runner 的一个用例。继承 `res://tests/support/test_harness.gd`，只实现 `_run_all()` 作为执行入口，复杂步骤可拆成辅助方法。不要重写 harness 的 `_initialize()`、`_execute()` 或 `_finish()`。

```gdscript
extends "res://tests/support/test_harness.gd"


func _run_all() -> void:
	var values: Array[String] = ["local"]
	_check(not values.is_empty(), "values are available")
	_eq(values.size(), 1, "one item")
	_ne(values[0], "", "item is not empty")
```

使用 `_check()`、`_eq()`、`_ne()` 汇总断言失败。harness 自动清理已登记目录，再输出 `PASS <文件名>` 并 `quit(0)`，或输出 `FAIL <文件名>: <detail>` 并 `quit(1)`；不要在异步任务或资源清理前提前退出。

- 不使用 `push_error()`、`push_warning()` 表示预期失败；让断言记录失败，避免引擎错误日志与预期路径混淆。
- 强类型声明，集合使用 `Array[T]`，依赖脚本使用顶层 `preload` 常量；字典读取使用 `.get(key, default)`。
- 单函数不超过 60 行，单行不超过 120 字符；拆分辅助函数时保留明确的行为断言。
- 文件只能写到临时目录，优先用 `_temp_dir()`；自行创建的资源、节点、线程和子进程也必须清理。
- 只能访问 `127.0.0.1`，不可引入真实账号、真实服务依赖或付费模型。先读生产实现与契约再写断言，不能用假对象的返回值证明生产行为。

新增后先用 `--script` 验证目标脚本，再运行所属组；跨层变更按影响范围运行全量。`support` 下的辅助脚本不被普通分组发现，自检失败脚本只由 `--self-check` 执行。

## 非 final audio_error 的会话语义

服务端以 `is_final_package` 标记句子结束，当前只在错误尾包发送 `audio_error=true`。
`ReplyCoordinator` 按包向 `ReplyAudio` 传递错误。显式非终包错误会提示用户，当前句仍可更新正文和接收音频，后续正常尾包按成功路径处理。错误尾包保留正文、结束该句并放行下一句，跳过播放回执。

`tests/session/test_reply_audio_errors.gd` 覆盖播放器和会话两层。`tests/session/test_reply_coordinator.gd` 使用分片 WAV 验证错误恢复、播放排空、逐句推进、回执去重与打断清理。

## 已知限制与缺口

### WebSocket 1013 的引擎映射

Godot 4.7.1 的 `WebSocketPeer` 对 close code **1012 / 1013 / 1014 返回 1002（Protocol error）**，1008 / 1011 正常。生产 transport 原本依据 1013 返回 `SYSTEM_RUNTIME_NOT_READY`，但该分支在当前引擎无法通过 1013 关闭帧端到端触发。

`tests/contract/test_ws_protocol.gd` 使用跨版本契约：1013 尝试不得被误判为 `auth_rejected`，必须进入重连，并保留实际关闭码的诊断。如果引擎返回原生 1013，断言 `SYSTEM_RUNTIME_NOT_READY`；当前引擎返回 1002 时断言 `CONNECTION_LOST`。这不代表已端到端验证当前引擎上的 1013 业务分类分支。升级引擎时应重新核验关闭码，再决定是否收紧断言。

## L6 启用路线（未实现）

按以下顺序增量启用，保持独立于 PR 的 L0–L5：

| 顺序 | 工作 | 建议判定标准 |
| --- | --- | --- |
| 1 | GPU 截图回归：固定引擎、显卡、字体、窗口与预览数据，建立离线截图基线 | 先验证尺寸和截图成功，再用 SSIM / 感知哈希比较；屏蔽时间与动态区域，通过人工标注样本校准阈值；差异图与原图可追溯 |
| 2 | 导出 EXE 启动冒烟：在独立临时用户目录启动实际导出产物 | 有限时启动与退出，日志无错误，验证所需 DLL / 资源加载；需要窗口证据时另取截图 |
| 3 | 真实 FastAPI E2E：本机真实服务端与专用一次性数据 | 注册 / 登录、历史同步、收发与重连通过，账号及数据可回收，网络仍只走 `127.0.0.1`；默认用确定性模型替身 |
| 4 | nightly 定时任务与真实服务端复用 | 新增跳过夹具模式和定时调度，逐阶段保存日志、JUnit、截图，任一阶段失败则任务失败，超时后进程和数据均清理 |

这些都是路线建议，当前 runner 不提供截图 SSIM / 感知哈希、导出 EXE 验收、真实服务端复用开关或 nightly 调度。现有 `--gpu` 只设置 `GODOT_TEST_GPU`，Godot 子进程仍由 runner 加上 `--headless`，不能视作已实现 GPU 截图回归。真实账号或付费模型如需单独验收，必须另行明确授权与隔离方案，不属于本套自动化测试。

## 目录速览

以下路径相对 `client-godot`：

```text
tests/
  run_tests.py   # 发现、进程隔离、超时、日志与 JUnit
  support/       # SceneTree harness、fake transport、自检失败用例
  fixtures/      # 本机 HTTP / WS / SSE / TLS 夹具
  unit/          # L1：12 例
  storage/       # L2：11 例
  session/       # L3：11 例
  contract/      # L4：6 例
  scenes/        # L5：5 例
```

完整检查入口为 `scripts/check.ps1`；回到 [客户端 README](../README.md)。
