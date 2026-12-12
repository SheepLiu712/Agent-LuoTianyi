# `chat.v1` 移动端文字聊天共享契约

本目录保存 Godot Android 文字聊天 MVP（Issue #519）与服务端之间的 wire 契约说明、共享夹具和夹具校验测试。移动端实现位于 `client-godot-mobile/`，服务端契约来源为 `server/` 现有实现；本目录不引入新的服务端行为，也不替代服务端测试。

## 范围

MVP 只覆盖 Android 文字聊天：

- `GET /auth/public_key`、`POST /auth/login`（RSA-OAEP-SHA-256 加密密码）
- `GET /history/state`、`GET /history`（`protocol_version=2`）
- `/chat_ws` 文字连接：`system_ready` → `user_auth` → `auth_ok` → `chat.ready`，`user_text` 发送与 `server_ack`，`message.committed` / `history.changed` / `message.processing_failed`，`hb_ping` / `hb_pong`

不在范围：注册、协议签署、记住账号、自动登录、离线历史、媒体上传/播放、Live2D、语音、通话、动态、数据迁移、iOS/鸿蒙，以及任何服务端改动。

## 唯一共享来源

| 夹具 | 定义 |
| --- | --- |
| `fixtures/auth.json` | 测试 RSA-2048 公钥、确定性 OAEP 向量（含 Unicode 密码）、非法输入与稳定错误码 `ENCRYPTION_ERROR` |
| `fixtures/ws_frames.json` | 文字连接的能力集合、事件顺序、ACK 正负例、通知、心跳、close code 与拒绝帧 |
| `fixtures/history.json` | 历史状态、首屏/旧页/重连补取页面、实时通知、去重与代际/账号/角色隔离用例 |

移动端 GDScript 测试和 `tests/test_contract_fixtures.py` 必须直接读取这些文件，不在各自源码中复制夹具数据。

`fixtures/auth.json` 中的密钥是**一次性测试密钥**：生成脚本在内存中创建密钥、用私钥验证密文可解密后丢弃私钥，只提交公钥与密文。不得将该密钥用于任何真实服务端。

重新生成：

```bash
python client-godot-mobile/scripts/generate_auth_fixture.py
```

## 关键契约

### 登录

- `GET /auth/public_key` → `{"public_key": "<PEM SubjectPublicKeyInfo>"}`
- `POST /auth/login` 请求体 `{"username": str, "password": "<base64(RSA-OAEP ciphertext)>", "request_token": false}`
- 密码算法：RSA-2048、`e=65537`、OAEP、`MGF1-SHA-256`、空 label；明文为 UTF-8 密码，最大 190 字节
- 成功响应 `data` 必须包含非空字符串 `user_id`、`login_token`、`message_token`；真实服务端 `user_id` 等于用户名
- 失败：HTTP 401 映射为 `AUTH_REJECTED`；网络失败与超时使用稳定本地错误码，不向 UI 暴露底层细节

### WebSocket

- URL：服务器地址 `https` → `wss` 后加 `/chat_ws`
- 能力：文字客户端只声明 `["negative_ack_v1"]`，**不得**声明 `chat_playback_v1`，也不得发送音频播放回执
- `user_auth` 的 payload 携带 `username`、`token`（即登录返回的 `message_token`）与 `capabilities`；`auth_ok` 返回协商后的能力
- `chat.ready` 必须满足 `schema_version == 1`、`character_id` 与当前角色一致、`interaction_id` 非空
- 发送：`user_text` 信封带 `client_msg_id`，payload 至少带 `message`；服务端以 `client_msg_id` 作为消息关联键，`server_ack` 通过 `reply_to` 关联，历史回执中的 `client_request_id` 与该键相同
- 负 ACK（`ok=false`）是终态失败，不伪造成功或音频回执
- close `1013` → 重连（系统未就绪）；认证阶段 close `1008` → 认证拒绝，回到登录页

### 历史

- 首屏：`GET /history` `direction=desc`、`through_index=latest_index`、`limit=30`
- 旧页：用上一页 `covered_range.after_index` 作为 `through_index` 继续 `desc`
- 重连补取：`GET /history/state` 后按 `after_index=本地最大 index`、`through_index=latest_index`、`direction=asc` 补齐
- 分页区间为 `(after_index, through_index]`；`has_more` 表示请求方向仍有更早/更新的数据
- 去重键为服务端 `uuid`：已存在的行保留本地较新内容，只补缺失字段；未知行按 `index` 插入到下一个锚点之前
- `history_epoch` 变化时清空当前时间线并重建；`user_id`/`character_id` 不匹配的状态、页面与通知必须拒绝

## 校验

```bash
python -m pytest contracts/chat_v1/tests/test_contract_fixtures.py -q
```

该测试只校验夹具自洽性与契约不变量，不代表服务端端到端可用；移动端 GDScript 测试是第二层消费方。
