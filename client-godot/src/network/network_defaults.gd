extends RefCounted
## 网络层默认端点、超时档位、请求体预算与重连节奏的唯一策略来源。
## 自定义服务器地址仍归账号所有，本模块只提供默认值。

const DEFAULT_SERVER_HOST := "www-api.u3493359.nyat.app"
const DEFAULT_SERVER_PORT := 11664
const DEFAULT_HTTP_TIMEOUT_SECONDS := 15.0
const MEDIA_TIMEOUT_SECONDS := 20.0
const IMAGE_TIMEOUT_SECONDS := 15.0
const MODEL_TIMEOUT_SECONDS := 120.0
const TRANSFER_TIMEOUT_SECONDS := 180.0
const PROBE_TIMEOUT_SECONDS := 5.0
const DEFAULT_MAX_BODY_BYTES := 8 * 1024 * 1024
const MODEL_MAX_BODY_BYTES := 8 * 1024 * 1024
const ACCOUNT_MAX_BODY_BYTES := 64 * 1024
const AGREEMENT_MAX_BODY_BYTES := 1024 * 1024
const MEDIA_JSON_MAX_BODY_BYTES := 1024 * 1024
const MEDIA_MAX_BODY_BYTES := 16 * 1024 * 1024
const TRANSFER_JSON_MAX_BODY_BYTES := 4 * 1024 * 1024
const TRANSFER_MAX_DOWNLOAD_BYTES := 1024 * 1024 * 1024
const TRANSFER_MEMORY_LIMIT_BYTES := 64 * 1024 * 1024
const TLS_MAX_BUNDLE_BYTES := 2 * 1024 * 1024
const AVATAR_RETRY_DELAYS_MS: Array[int] = [10000, 30000, 120000]
const HISTORY_RETRY_DELAY_SECONDS := 1.0
const DNS_TIMEOUT_MS := 5000
const TCP_TIMEOUT_MS := 5000
const TLS_TIMEOUT_MS := 8000
const WS_TIMEOUT_MS := 10000
const CERT_TIMEOUT_MS := 5000

const MAX_PACKET_BYTES := 8 * 1024 * 1024
const CLIENT_MSG_ID_BYTES := 16
const HEARTBEAT_PING_INTERVAL_MS := 10000
const HEARTBEAT_RESPONSE_TIMEOUT_MS := 15000
const SOCKET_IDLE_TIMEOUT_MS := 35000
const AUDIO_SUMMARY_INTERVAL_MS := 30000
const CONNECT_TIMEOUT_MS := 8000
const AUTH_SEND_TIMEOUT_MS := 5000
const AUTH_READY_TIMEOUT_MS := 15000
const RECONNECT_BASE_DELAY_MS := 2000
const RECONNECT_MAX_DELAY_MS := 30000

const PROFILE_STANDARD := "standard"
const PROFILE_WEAK := "weak"
const WEAK_PROFILE_TIMEOUT_FACTOR := 2.5

static var _timeout_profile := PROFILE_STANDARD


static func get_default_server() -> String:
	return "https://%s:%d" % [DEFAULT_SERVER_HOST, DEFAULT_SERVER_PORT]


static func set_timeout_profile(profile: String) -> void:
	if profile in [PROFILE_STANDARD, PROFILE_WEAK]:
		_timeout_profile = profile


static func effective_timeout_seconds(standard_seconds: float) -> float:
	var factor := (
		WEAK_PROFILE_TIMEOUT_FACTOR
		if _timeout_profile == PROFILE_WEAK
		else 1.0
	)
	return standard_seconds * factor


static func effective_timeout_ms(standard_ms: int) -> int:
	return int(effective_timeout_seconds(float(standard_ms)))
