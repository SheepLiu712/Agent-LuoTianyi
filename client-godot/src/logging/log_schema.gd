extends RefCounted
## 四域日志的公共 schema：业务领域分类与严重程度解耦。
## 分类只回答「这条日志属于哪个领域」，级别只回答「有多严重」。
## 该文件只持有规则与静态 RegEx 缓存；ClientLog 通过静态函数读取规则。

const CATEGORIES: Array[String] = [
	"business", "network", "storage", "system",
]
const CATEGORY_LABELS := {
	"business": "业务流", "network": "网络通信", "storage": "存储持久化", "system": "系统诊断",
}
const LEVELS: Array[String] = [
	"DEBUG", "INFO", "WARN", "ERROR",
]
const OUTCOMES: Array[String] = [
	"success", "failure", "cancelled", "denied", "unknown",
]
const OUTCOME_SUCCESS := "success"
const OUTCOME_FAILURE := "failure"
const ORIGINS: Array[String] = [
	"client", "network", "server", "upstream", "none", "unknown",
]
const ORIGIN_LABELS := {
	"client": "客户端", "network": "网络链路", "server": "服务端",
	"upstream": "上游服务", "none": "无", "unknown": "未知",
}
const CHANNELS: Array[String] = [
	"http", "ws", "ui", "app",
]
const SCOPES: Array[String] = [
	"sqlite", "file", "unknown",
]
const MODULES: Array[String] = [
	"app", "account", "network", "message", "audio", "cache", "history", "settings", "dynamics", "engine",
]

const CLIENT_CODES: Array[String] = [
	"INVALID_INPUT", "INVALID_JSON", "MODEL_DISABLED", "MODEL_INVALID", "MODEL_BUSY", "MODEL_FIELDS_REQUIRED",
	"MODEL_KIND_MISMATCH", "MODEL_CAPABILITY_MISMATCH", "STREAMING_NOT_SUPPORTED", "UNKNOWN_MODEL_TYPE",
	"INVALID_CONFIG", "PLAINTEXT_CONFIRMATION_REQUIRED", "KEY_UNAVAILABLE", "SAVE_FAILED", "SETTINGS_SAVE_FAILED",
	"STORAGE_ERROR", "STORAGE_UNAVAILABLE", "CACHE_WRITE_FAILED", "CACHE_CLEAR_FAILED", "CACHE_SQL_FAILED",
	"CACHE_CONNECTION_INVALID", "IMAGE_READ_FAILED", "IMAGE_TOO_LARGE", "IMAGE_FORMAT", "INVALID_IMAGE",
	"IMAGE_DIMENSIONS", "IMAGE_MISSING", "AVATAR_WRITE_FAILED", "NO_ACCOUNT", "INVALID_WAV", "UNSUPPORTED_FORMAT",
	"TRUNCATED_AUDIO", "EMPTY_AUDIO", "DECODER_UNAVAILABLE", "PLAYBACK_FAILED", "REPLAY_FAILED", "AUDIO_ERROR",
	"BUFFER_LIMIT", "TARGET_INVALID", "TARGET_MISSING", "SOURCE_EMPTY", "SOURCE_NOT_FOUND", "SOURCE_UNREADABLE",
	"ALREADY_CACHED", "UNSUPPORTED_IMAGE", "SEND_REJECTED", "CREDENTIAL_UNAVAILABLE", "PROTECT_FAILED",
	"UNPROTECT_FAILED", "SECURITY_UNAVAILABLE", "UI_ERROR", "INSECURE_SERVER", "LOG_PENDING_DROPPED",
	"LOG_LIMIT_REACHED", "TLS_BUNDLE_MISSING", "TLS_BUNDLE_INVALID", "TLS_BUNDLE_TOO_LARGE",
	"TRUNCATED_STREAM", "CONNECT_FAILED", "REQUEST_FAILED", "INVALID_URL", "FILE_PICKER_UNAVAILABLE",
	"NOT_IMPLEMENTED", "LOCAL_MESSAGE_MISSING", "POST_MISSING", "CACHE_METADATA_INVALID",
	"UNKNOWN_STORAGE_OPERATION", "HISTORY_IDENTITY_MISMATCH", "HISTORY_IDENTITY_CONFLICT",
	"HISTORY_CLEAR_FAILED", "CACHE_RESET_FAILED", "TRANSFER_FAILED", "INVALID_PREVIEW",
	"ASSET_STORE_UNCONFIGURED", "IMAGE_WRITE_FAILED", "PROCESSING_FAILED", "INVALID_SLOT",
]
const NETWORK_CODES: Array[String] = [
	"NETWORK_ERROR", "TIMEOUT", "CONNECTION_FAILED", "CONNECT_TIMEOUT", "DISCONNECTED", "TRANSPORT_STOPPED",
	"ACK_TIMEOUT", "AUTH_TIMEOUT", "PUBLIC_KEY_ERROR", "CHAT_READY_TIMEOUT", "HEARTBEAT_TIMEOUT",
	"CONNECTION_LOST", "AUTH_UNAVAILABLE", "MISSING_AUTH_FIELDS", "AUTH_ATTEMPTS_EXCEEDED",
	"BODY_LIMIT_EXCEEDED",
]
const SERVER_CODES: Array[String] = [
	"AUTH_REJECTED", "HTTP_ERROR", "SERVER_ERROR", "INVALID_RESPONSE", "HISTORY_FAILED", "HISTORY_INVALID",
	"HISTORY_DUPLICATE", "NOT_FOUND", "COMMENT_NOT_ALLOWED", "INVALID_REPLY_TARGET",
]
const UPSTREAM_CODES: Array[String] = [
	"REMOTE_AUDIO_ERROR", "TTS_EMPTY", "TTS_STREAM_ERROR", "TTS_CANCELLED", "AUDIO_TIMEOUT", "MODEL_ERROR",
]
const GENERAL_CODES: Array[String] = [
	"OK", "UNKNOWN", "BUSY", "CANCELLED", "ENCRYPTION_ERROR", "NO_SAVED_LOGIN", "LOGGED_OUT", "PENDING",
	"DELIVERY_UNCERTAIN", "INVALID_BASE64", "STREAM_FINISHED", "STOPPED", "INTERRUPTED", "ENGINE_ERROR",
	"ENGINE_WARNING", "ENGINE_SCRIPT", "ENGINE_SHADER", "HISTORY_EPOCH_MISMATCH", "ACCOUNT_START_FAILED",
	"SERVER_CHANGED", "ACCOUNT_SELECTED", "OPTIONS_CHANGED", "ACCOUNT_REMOVED", "CHECKING_SERVER", "UNAVAILABLE",
	"SEND_FAILED", "SYSTEM_RUNTIME_NOT_READY", "STORAGE_RUNNING", "STALE_SCOPE", "SCHEMA_MISSING",
	"ABNORMAL_SHUTDOWN", "LLM_CLIENT_ERROR",
]
const CODES: Array[String] = (
	CLIENT_CODES + NETWORK_CODES + SERVER_CODES + UPSTREAM_CODES + GENERAL_CODES
)
const PHASE_COMPLETE := "complete"
const PHASE_STARTING := "starting"
const PHASE_STOPPED := "stopped"
const PHASE_OPEN := "open"
const PHASE_ABNORMAL := "abnormal"
const PHASE_RUNNING := "running"
const PHASE_UNKNOWN := "unknown"
const PHASE_QUEUED := "queued"
const PHASE_RECEIVED := "received"
const PHASE_ERROR := "error"
const PHASE_FAILED := "failed"
const PHASE_PLAYING := "playing"
const PHASE_PAUSED := "paused"
const PHASE_WARNING := "warning"
const PHASE_RECEIVING := "receiving"
const PHASE_DECODED := "decoded"
const PHASES: Array[String] = [
	"saving", "first_loading", "first_failed", "idle", "connecting", "authenticating", "initializing", "ready",
	"reconnecting", "auth_rejected", "signed_out", "signed_in", "busy", PHASE_QUEUED, "sending", "sent", PHASE_RECEIVED,
	PHASE_FAILED, "uncertain", "loading", PHASE_COMPLETE, PHASE_ERROR, PHASE_WARNING, "skipped", PHASE_PLAYING,
	PHASE_PAUSED, PHASE_STOPPED, PHASE_RECEIVING, PHASE_DECODED, "begin", "committed", "rolled_back",
	"begin_failed", "commit_failed", "rollback_failed", PHASE_STARTING, PHASE_RUNNING, "stopping", "start", "stop",
	PHASE_OPEN, "close", "close_dialog", PHASE_UNKNOWN, PHASE_ABNORMAL,
]
const METRICS: Array[String] = [
	"has_audio", "audio_chars", "bytes", "frames", "sample_rate", "channels", "bits", "final", "audio_error",
	"queued", "volume", "latency_ms", "skips", "count", "status", "index", "duration_ms", "uptime_ms", "pid",
	"queue_depth", "memory_bytes", "objects", "draw_calls", "fps", "avg_ms", "max_ms", "failures", "affected_rows",
	"seq", "window_ms", "next_end",
]
const STRING_FIELDS: Array[String] = [
	"detail", "code", "phase", "module", "level", "category", "channel", "action", "method", "route", "target",
	"outcome", "origin", "reason_code", "subject", "trace_id", "transaction_id", "scope", "operation",
	"schema_missing", "reply_id", "reason", "previous_run_id", "storage", "initial", "catchup", "older", "model_type",
]
const SUBJECT_SECRET_KEYS: Array[String] = [
	"token", "password", "passwd", "secret", "authorization", "auth", "cookie", "key", "cipher", "private",
	"credential", "body", "content", "text", "audio", "base64", "message",
]

const MAX_TOKEN_LENGTH := 64
const MAX_TRACE_ID_LENGTH := 64
const TRACE_ID_RANDOM_BYTES := 8
const MAX_ACTION_LENGTH := 32
const MAX_METHOD_LENGTH := 16
const MAX_TEXT_LENGTH := 1024
const MAX_STACK_FRAMES := 12
const MAX_STACK_FRAME_LENGTH := 240
const MAX_DATA_KEYS := 16
const MAX_DATA_STRING_LENGTH := 256
const MAX_DATA_KEY_LENGTH := 64
const SUBJECT_HASH_LENGTH := 12
const MAX_ROUTE_PATH_LENGTH := 63
const MIN_PORT := 1
const MAX_PORT := 65535
const DEFAULT_HTTPS_PORT := 443
const DEFAULT_HTTP_PORT := 80

const CATEGORY_REQUIRED := {
	"business": ["phase"],
	"network": ["channel", "route", "outcome", "duration_ms"],
	"storage": ["scope", "operation", "outcome", "duration_ms"],
	"system": [],
}
const CATEGORY_DEFAULTS := {
	"channel": "app", "route": "/unknown", "duration_ms": 0, "outcome": "unknown",
	"scope": "unknown", "operation": "unknown", "phase": PHASE_UNKNOWN,
}

const EVENT_REGISTRY := {
	"app_close_persistence": {"category": "business", "module": "app", "message": "退出前持久化", "phase": PHASE_COMPLETE},
	"app_started": {"category": "business", "module": "app", "message": "客户端启动", "phase": PHASE_STARTING},
	"app_stopped": {"category": "business", "module": "app", "message": "客户端正常退出", "phase": PHASE_STOPPED},
	"window_state_changed": {"category": "business", "module": "app", "message": "窗口状态变化", "phase": PHASE_OPEN},
	"previous_run_incomplete": {"category": "business", "module": "app", "message": "上次运行未正常结束", "phase": PHASE_ABNORMAL},
	"account_lifecycle": {"category": "business", "module": "account", "message": "账号生命周期", "phase": PHASE_RUNNING},
	"account_state": {"category": "business", "module": "account", "message": "账户操作状态", "phase": PHASE_UNKNOWN},
	"connection_state": {"category": "business", "module": "network", "message": "聊天连接状态变化", "phase": PHASE_UNKNOWN},
	"history_state": {"category": "business", "module": "history", "message": "历史同步状态", "phase": PHASE_UNKNOWN},
	"dynamics_state": {"category": "business", "module": "dynamics", "message": "动态读取与写入状态", "phase": PHASE_UNKNOWN},
	"message_queued": {"category": "business", "module": "message", "message": "消息已进入发送队列", "phase": PHASE_QUEUED},
	"message_delivery": {"category": "business", "module": "message", "message": "消息投递状态", "phase": PHASE_UNKNOWN},
	"message_reply_received": {"category": "business", "module": "message", "message": "收到回复", "phase": PHASE_RECEIVED},
	"message_error": {"category": "business", "module": "message", "message": "消息处理失败", "phase": PHASE_ERROR},
	"history_reconcile": {"category": "business", "module": "history", "message": "送达不确定后的历史对账", "phase": PHASE_COMPLETE},
	"settings_models": {"category": "business", "module": "settings", "message": "模型配置状态", "phase": PHASE_UNKNOWN},
	"settings_preference": {"category": "business", "module": "settings", "message": "相处偏好操作", "phase": PHASE_UNKNOWN},
	"settings_save_failed": {"category": "business", "module": "settings", "message": "设置保存失败", "phase": PHASE_FAILED},
	"avatar_applied": {"category": "business", "module": "app", "message": "头像应用", "phase": PHASE_COMPLETE},
	"model_execution": {"category": "business", "module": "settings", "message": "模型请求执行", "phase": PHASE_COMPLETE},
	"account_auth": {"category": "business", "module": "account", "message": "账号认证事件", "phase": PHASE_COMPLETE},
	"dynamics_post_publish": {"category": "business", "module": "dynamics", "message": "发布动态", "phase": PHASE_COMPLETE},
	"dynamics_comment_created": {"category": "business", "module": "dynamics", "message": "发表评论", "phase": PHASE_COMPLETE},
	"dynamics_comment_rejected": {"category": "business", "module": "dynamics", "message": "评论被拒绝", "phase": PHASE_FAILED},
	"audio_receive_finished": {"category": "business", "module": "audio", "message": "音频接收结束", "phase": PHASE_COMPLETE},
	"audio_playback_started": {"category": "business", "module": "audio", "message": "开始播放在线语音", "phase": PHASE_PLAYING},
	"audio_playback_finished": {"category": "business", "module": "audio", "message": "在线语音播放结束", "phase": PHASE_COMPLETE},
	"audio_replay_started": {"category": "business", "module": "audio", "message": "开始重放", "phase": PHASE_PLAYING},
	"audio_replay_paused": {"category": "business", "module": "audio", "message": "重放已暂停", "phase": PHASE_PAUSED},
	"audio_replay_resumed": {"category": "business", "module": "audio", "message": "继续重放", "phase": PHASE_PLAYING},
	"audio_replay_stopped": {"category": "business", "module": "audio", "message": "重放已停止", "phase": PHASE_STOPPED},
	"audio_replay_finished": {"category": "business", "module": "audio", "message": "重放结束", "phase": PHASE_COMPLETE},
	"audio_replay_preempted": {"category": "business", "module": "audio", "message": "在线语音打断本地重放", "phase": PHASE_WARNING},
	"audio_underrun": {"category": "business", "module": "audio", "message": "音频缓冲暂时不足", "phase": PHASE_WARNING},
	"audio_error": {"category": "business", "module": "audio", "message": "音频处理失败", "phase": PHASE_ERROR},
	"audio_frames_received": {"category": "business", "module": "audio", "message": "收到音频数据", "phase": PHASE_RECEIVING},
	"audio_format_detected": {"category": "business", "module": "audio", "message": "已识别音频格式", "phase": PHASE_DECODED},
	"audio_decoded": {"category": "business", "module": "audio", "message": "音频解码完成", "phase": PHASE_DECODED},
	"network_http": {"category": "network", "module": "network", "message": "HTTP 请求", "phase": PHASE_COMPLETE},
	"network_http_summary": {"category": "network", "module": "network", "message": "HTTP 请求汇总", "phase": PHASE_COMPLETE},
	"network_probe": {"category": "network", "module": "network", "message": "网络连通性探测", "phase": PHASE_COMPLETE},
	"network_ws": {"category": "network", "module": "network", "message": "WebSocket 访问", "phase": PHASE_COMPLETE},
	"network_ws_auth": {"category": "network", "module": "network", "message": "WebSocket 认证", "phase": PHASE_COMPLETE},
	"network_ws_audio_summary": {
		"category": "network",
		"module": "network",
		"message": "WebSocket 音频汇总",
		"phase": PHASE_COMPLETE,
	},
	"storage_sqlite_operation": {
		"category": "storage",
		"module": "history",
		"message": "SQLite 操作",
		"phase": PHASE_COMPLETE,
	},
	"storage_scope_guard": {"category": "storage", "module": "history", "message": "数据作用域检查", "phase": PHASE_COMPLETE},
	"storage_file_write": {"category": "storage", "module": "app", "message": "文件写入", "phase": PHASE_COMPLETE},
	"storage_credential": {"category": "storage", "module": "account", "message": "凭据读写", "phase": PHASE_COMPLETE},
	"storage_cache_cleared": {"category": "storage", "module": "cache", "message": "已执行语音缓存清理", "phase": PHASE_COMPLETE},
	"storage_cache_write_failed": {"category": "storage", "module": "cache", "message": "缓存写入失败", "phase": PHASE_ERROR},
	"storage_media_scan": {"category": "storage", "module": "cache", "message": "扫描媒体缓存", "phase": PHASE_COMPLETE},
	"storage_media_scan_failed": {"category": "storage", "module": "cache", "message": "媒体缓存目录不可用", "phase": PHASE_FAILED},
	"storage_avatar_clear_failed": {"category": "storage", "module": "app", "message": "头像清理失败", "phase": PHASE_ERROR},
	"storage_avatar_save_failed": {"category": "storage", "module": "app", "message": "头像保存失败", "phase": PHASE_ERROR},
	"storage_history_image_ready": {
		"category": "storage",
		"module": "history",
		"message": "历史图片就绪",
		"phase": PHASE_COMPLETE,
	},
	"storage_history_image_failed": {
		"category": "storage",
		"module": "history",
		"message": "历史图片处理失败",
		"phase": PHASE_ERROR,
	},
	"storage_image_operation": {"category": "storage", "module": "history", "message": "图片处理", "phase": PHASE_COMPLETE},
	"history_storage_unavailable": {
		"category": "storage",
		"module": "history",
		"message": "本地历史库不可用",
		"phase": PHASE_FAILED,
	},
	"state_snapshot": {"category": "system", "module": "app", "message": "运行状态快照", "phase": PHASE_RUNNING},
	"ui_access": {"category": "system", "module": "app", "message": "界面访问", "phase": PHASE_COMPLETE},
	"ui_error_shown": {"category": "system", "module": "app", "message": "已通过弹窗提示用户错误", "phase": PHASE_FAILED},
	"system_security_component": {"category": "system", "module": "account", "message": "安全组件检查", "phase": PHASE_FAILED},
	"system_tls_trust": {"category": "system", "module": "network", "message": "TLS 信任源快照", "phase": PHASE_COMPLETE},
	"system_startup": {"category": "system", "module": "app", "message": "启动阶段耗时", "phase": PHASE_COMPLETE},
	"system_resource_sample": {"category": "system", "module": "app", "message": "资源占用采样", "phase": PHASE_COMPLETE},
	"system_queue_depth": {"category": "system", "module": "app", "message": "队列深度", "phase": PHASE_COMPLETE},
	"engine_error": {"category": "system", "module": "engine", "message": "引擎报告错误", "phase": PHASE_ERROR},
	"engine_warning": {"category": "system", "module": "engine", "message": "引擎报告警告", "phase": PHASE_WARNING},
	"engine_error_repeated": {"category": "system", "module": "engine", "message": "引擎重复错误", "phase": PHASE_ERROR},
	"engine_warning_repeated": {"category": "system", "module": "engine", "message": "引擎重复警告", "phase": PHASE_WARNING},
	"log_pending_dropped": {"category": "system", "module": "app", "message": "日志后台队列溢出丢弃", "phase": PHASE_WARNING},
	"log_limit_reached": {"category": "system", "module": "app", "message": "日志容量达到上限", "phase": PHASE_ERROR},
}

static var _patterns: Array[RegEx] = []
static var _token_pattern: RegEx
static var _trace_pattern: RegEx
static var _route_pattern: RegEx

static func is_category(value: Variant) -> bool:
	return value is String and value in CATEGORIES

static func is_level(value: Variant) -> bool:
	return value is String and value in LEVELS

static func is_outcome(value: Variant) -> bool:
	return value is String and value in OUTCOMES

static func is_origin(value: Variant) -> bool:
	return value is String and value in ORIGINS

static func is_channel(value: Variant) -> bool:
	return value is String and value in CHANNELS

static func is_scope(value: Variant) -> bool:
	return value is String and value in SCOPES

static func infer_origin(event: String, fields: Dictionary, category: String) -> String:
	var explicit: Variant = fields.get("origin")
	if is_origin(explicit):
		return explicit
	var code := str(fields.get("code", fields.get("reason_code", "")))
	var outcome := str(fields.get("outcome", "unknown"))
	if event.begins_with("network_http"):
		return _http_origin(fields)
	if event.begins_with("network_ws"):
		return _ws_origin(fields, code)
	if event.begins_with("engine_"):
		return _engine_origin(fields)
	if not code.is_empty():
		var by_code := _code_origin(code)
		if by_code != "unknown":
			return by_code
	if outcome == "failure":
		return "network" if category == "network" else "client"
	return "none"

static func _http_origin(fields: Dictionary) -> String:
	if str(fields.get("outcome", "")) != "failure":
		return "none"
	return "network" if int(fields.get("status", 0)) <= 0 else "server"

static func _ws_origin(fields: Dictionary, code: String) -> String:
	if str(fields.get("outcome", "")) not in ["failure", "denied"]:
		return "none"
	if code in SERVER_CODES:
		return "server"
	var by_code := _code_origin(code)
	if by_code != "unknown":
		return by_code
	return "network"

static func _engine_origin(fields: Dictionary) -> String:
	var detail := str(fields.get("detail", "")).to_lower()
	if detail.contains("tls") or detail.contains("ssl") or detail.contains("cert") or detail.contains("handshake"):
		return "network"
	return "client"

static func _code_origin(code: String) -> String:
	if code in CLIENT_CODES:
		return "client"
	if code in NETWORK_CODES:
		return "network"
	if code in SERVER_CODES:
		return "server"
	if code in UPSTREAM_CODES:
		return "upstream"
	return "unknown"

static func get_category_for(event: String, fields: Dictionary = {}) -> String:
	var explicit: Variant = fields.get("category")
	if is_category(explicit):
		return explicit
	if EVENT_REGISTRY.has(event):
		return str(EVENT_REGISTRY.get(event, {}).get("category", "system"))
	return "system"

static func explain_event(event: String) -> String:
	if EVENT_REGISTRY.has(event):
		return str(EVENT_REGISTRY.get(event, {}).get("message", "客户端活动"))
	return "客户端活动"

static func get_module_for(event: String, fields: Dictionary = {}) -> String:
	var explicit: Variant = fields.get("module")
	if explicit is String and explicit in MODULES:
		return explicit
	if EVENT_REGISTRY.has(event):
		return str(EVENT_REGISTRY.get(event, {}).get("module", "app"))
	return "app"

static func get_default_level(_category: String, fields: Dictionary = {}) -> String:
	var outcome := str(fields.get("outcome", "unknown"))
	if outcome == "failure" or fields.get("phase") == "error":
		return "ERROR"
	if outcome in ["cancelled", "denied"] or fields.get("phase") == "warning":
		return "WARN"
	return "INFO"

static func get_required_fields(category: String) -> Array[String]:
	var required: Array[String] = []
	required.assign(CATEGORY_REQUIRED.get(category, []))
	return required

static func get_missing_fields(category: String, entry: Dictionary) -> Array[String]:
	var missing: Array[String] = []
	for key in get_required_fields(category):
		if not entry.has(key):
			missing.append(key)
	return missing

static func apply_defaults(entry: Dictionary, category: String) -> Array[String]:
	var missing := get_missing_fields(category, entry)
	for key in get_required_fields(category):
		if not entry.has(key):
			entry[key] = _copy_default(CATEGORY_DEFAULTS.get(key, null))
	if not missing.is_empty():
		entry["schema_missing"] = ",".join(missing)
	return missing

static func _copy_default(value: Variant) -> Variant:
	if value is Array:
		return value.duplicate()
	if value is Dictionary:
		return value.duplicate(true)
	return value

static func is_token(value: Variant, max_len: int = MAX_TOKEN_LENGTH) -> bool:
	if not value is String or value.is_empty() or value.length() > max_len:
		return false
	if _token_pattern == null:
		_token_pattern = RegEx.new()
		_token_pattern.compile("^[A-Za-z0-9_:-]+$")
	return _token_pattern.search(value) != null

static func is_trace_id(value: Variant) -> bool:
	if not value is String or value.length() > MAX_TRACE_ID_LENGTH:
		return false
	if _trace_pattern == null:
		_trace_pattern = RegEx.new()
		_trace_pattern.compile("^[a-z]{2,12}_[a-f0-9]{8,40}$")
	return _trace_pattern.search(value) != null

static func new_trace_id(prefix: String = "tr") -> String:
	return "%s_%s" % [prefix, Crypto.new().generate_random_bytes(TRACE_ID_RANDOM_BYTES).hex_encode()]

static func new_transaction_id() -> String:
	return "tx_%s" % Crypto.new().generate_random_bytes(TRACE_ID_RANDOM_BYTES).hex_encode()

static func safe_code(value: Variant) -> String:
	return value if value is String and value in CODES else "UNKNOWN"

static func safe_phase(value: Variant) -> String:
	return value if value is String and value in PHASES else "UNKNOWN"

static func get_route_for(url: String) -> String:
	var path := url
	var scheme := path.find("://")
	if scheme >= 0:
		var slash := path.find("/", scheme + 3)
		path = "/" if slash < 0 else path.substr(slash)
	var query := path.find("?")
	if query >= 0:
		path = path.left(query)
	for known in ["/auth/public_key", "/auth/login", "/auth/register", "/auth/reset_account", "/auth/auto_login",
			"/history", "/get_image", "/chat/completions", "/llm/client-model-types",
			"/preference/get", "/preference/overwrite"]:
		if path == known:
			return known
	if path.begins_with("/auth/"):
		return "/auth/" + path.get_file()
	if path.begins_with("/dynamics"):
		return "/dynamics/*"
	if path.is_empty():
		return "/unknown"
	return "/" + path.get_slice("/", 1)

static func safe_route(value: Variant) -> String:
	if not value is String:
		return "/unknown"
	var text: String = str(value).strip_edges()
	if text.contains("://"):
		return get_route_for(text)
	var query: int = text.find("?")
	if query >= 0:
		text = text.left(query)
	if text.is_empty():
		return "/unknown"
	if not text.begins_with("/"):
		text = "/" + text
	if _route_pattern == null:
		_route_pattern = RegEx.new()
		_route_pattern.compile("^/[A-Za-z0-9_./*-]{0,%d}$" % MAX_ROUTE_PATH_LENGTH)
	return text if _route_pattern.search(text) != null else "/unknown"

## 只保留 scheme://host[:port]：用于日志里区分实际连的是哪个地址，去掉路径、查询和凭据。
static func get_origin_for(url: String) -> String:
	var parts := _origin_parts(url)
	if parts.is_empty():
		return ""
	return _canonical_origin(
		str(parts.get("scheme", "")), str(parts.get("host", "")), str(parts.get("port", ""))
	)

## 拆出 scheme 与 host/port 原始片段；任何不合法输入都返回空字典。
static func _origin_parts(url: String) -> Dictionary:
	var text := url.strip_edges()
	var scheme_end := text.find("://")
	if scheme_end <= 0:
		return {}
	var scheme := text.left(scheme_end).to_lower()
	if scheme != "http" and scheme != "https":
		return {}
	var authority := _origin_authority(text.substr(scheme_end + 3))
	if authority.is_empty():
		return {}
	var host_port := _split_host_port(authority)
	if host_port.is_empty():
		return {}
	return {"scheme": scheme, "host": host_port[0].to_lower(), "port": host_port[1]}

static func _origin_authority(rest: String) -> String:
	var end := rest.length()
	for separator in ["/", "?", "#"]:
		var index := rest.find(separator)
		if index >= 0 and index < end:
			end = index
	var authority := rest.left(end)
	var at := authority.rfind("@")
	if at >= 0:
		authority = authority.substr(at + 1)
	return authority

static func _split_host_port(authority: String) -> Array[String]:
	if authority.is_empty():
		return []
	if authority.begins_with("["):
		var close := authority.find("]")
		if close < 0:
			return []
		var host := authority.left(close + 1)
		var port := ""
		if authority.length() > close + 1 and authority.substr(close + 1, 1) == ":":
			port = authority.substr(close + 2)
		return [host, port]
	if authority.count(":") == 1:
		var colon := authority.find(":")
		return [authority.left(colon), authority.substr(colon + 1)]
	return [authority, ""]

static func _canonical_origin(scheme: String, host: String, port: String) -> String:
	if host.is_empty():
		return ""
	if port.is_empty():
		return "%s://%s" % [scheme, host]
	if not port.is_valid_int() or int(port) < MIN_PORT or int(port) > MAX_PORT:
		return ""
	var canonical := str(int(port))
	if _is_default_port(scheme, canonical):
		return "%s://%s" % [scheme, host]
	return "%s://%s:%s" % [scheme, host, canonical]

static func _is_default_port(scheme: String, port: String) -> bool:
	if scheme == "https":
		return port == str(DEFAULT_HTTPS_PORT)
	if scheme == "http":
		return port == str(DEFAULT_HTTP_PORT)
	return false

static func safe_action(value: Variant) -> String:
	if not value is String:
		return "unknown"
	var text: String = str(value).strip_edges().to_lower()
	return text if is_token(text, MAX_ACTION_LENGTH) else "unknown"

static func safe_method(value: Variant) -> String:
	if not value is String:
		return ""
	var text: String = str(value).strip_edges().to_upper()
	return text if is_token(text, MAX_METHOD_LENGTH) else ""

static func sanitize_text(value: Variant, max_len: int = MAX_TEXT_LENGTH) -> String:
	if value == null:
		return ""
	var text := str(value).replace("\r", " ").replace("\n", " ")
	_ensure_patterns()
	for pattern in _patterns:
		text = _redact_pattern(pattern, text)
	text = text.strip_edges()
	if text.length() > max_len:
		text = text.left(maxi(0, max_len - 3)) + "..."
	return text

static func _ensure_patterns() -> void:
	if not _patterns.is_empty():
		return
	var specs: Array[Array] = [
		["(?i)\\b(bearer)\\s+[A-Za-z0-9._~+/=-]+", "$1 ***"],
		# 同时覆盖裸键、JSON 引号键和 access_token/x-api-key 等常见命名。
		[
			"(?i)\\b((?:access|refresh|message|login|auth|session|api|id)?[_-]?token"
			+ "|password|passwd|secret|authorization|x-api-key"
			+ "|api[_-]?key|apikey|cookie|cipher|credential|key)[\"']?\\s*[:=]\\s*[\"']?[^\"'\\s,;}\\]]+",
			"$1=***"
		],
		["[A-Za-z0-9+/]{80,}={0,2}", "[redacted-base64]"],
		["[A-Za-z]:\\\\[^\\s\"']+", "<abs>"],
	]
	for spec in specs:
		var pattern := RegEx.new()
		pattern.compile(spec[0])
		pattern.set_meta("replacement", spec[1])
		_patterns.append(pattern)

static func _redact_pattern(pattern: RegEx, text: String) -> String:
	return pattern.sub(text, pattern.get_meta("replacement", ""), true)

static func sanitize_stack(frames: Variant, max_frames: int = MAX_STACK_FRAMES) -> Array[String]:
	var result: Array[String] = []
	if not frames is Array:
		return result
	for frame in frames:
		if result.size() >= max_frames:
			break
		if frame is Dictionary:
			var function := str(frame.get("function", frame.get("func", "")))
			var source := str(frame.get("source", frame.get("file", "")))
			var line := int(frame.get("line", 0))
			var path := _safe_path(source)
			var text := "%s@%s:%d" % [function, path, line] if not function.is_empty() else "%s:%d" % [path, line]
			result.append(sanitize_text(text, MAX_STACK_FRAME_LENGTH))
		elif frame is String:
			result.append(sanitize_text(frame, MAX_STACK_FRAME_LENGTH))
	return result

static func _safe_path(value: String) -> String:
	if value.begins_with("res://") or value.begins_with("user://"):
		return value
	if value.is_empty():
		return ""
	return "<abs>/" + value.get_file()

static func sanitize_data(
	value: Variant, max_keys: int = MAX_DATA_KEYS, max_str: int = MAX_DATA_STRING_LENGTH
) -> Dictionary:
	var result: Dictionary = {}
	if not value is Dictionary:
		return result
	for key in value:
		if result.size() >= max_keys:
			break
		var name := str(key)
		if not _valid_data_key(name):
			continue
		var item: Variant = value.get(key)
		if _is_scalar(item):
			result[name] = _scalar(item, max_str)
	return result

static func _valid_data_key(name: String) -> bool:
	return not name.is_empty() and name.length() <= MAX_DATA_KEY_LENGTH and is_token(name) and not _is_secret_key(name)

static func _is_scalar(value: Variant) -> bool:
	return value is bool or value is int or (value is float and is_finite(value)) or value is String

static func _scalar(value: Variant, max_str: int) -> Variant:
	return sanitize_text(value, max_str) if value is String else value

static func _is_secret_key(key: String) -> bool:
	var lower := key.to_lower()
	for secret in SUBJECT_SECRET_KEYS:
		if lower.contains(secret):
			return true
	return false

static func hash_subject(server: String, username: String) -> String:
	if server.is_empty() and username.is_empty():
		return ""
	return JSON.stringify([server, username]).sha256_text().left(SUBJECT_HASH_LENGTH)
