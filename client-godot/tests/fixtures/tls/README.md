# TLS 测试夹具

本目录的证书与私钥仅用于 `tests/websocket/test_tls_diagnostics.gd` 和
`tests/test_tls_trust.gd` 的本地回环夹具，不对应任何真实服务或账号。

- `ca.pem` / `ca.key`：测试根 CA，有效期至 2036-11-28。
- `trusted_server.*`：由测试 CA 签发，SAN 含 `DNS:t20.local,IP:127.0.0.1`。
- `untrusted_server.*`：自签证书，用于验证不可信链路失败。

私钥是公开的测试材料，禁止用于生产环境。重新生成命令见
`tests/websocket/test_tls_diagnostics.gd` 顶部注释。
