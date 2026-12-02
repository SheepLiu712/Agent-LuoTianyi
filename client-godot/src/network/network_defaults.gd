extends RefCounted
## Shared network budgets; saved custom server addresses remain account-owned.
const DEFAULT_SERVER_HOST := "www-api.u3493359.nyat.app"
const DEFAULT_SERVER_PORT := 11664
const DEFAULT_SERVER := "https://www-api.u3493359.nyat.app:11664"
const DEFAULT_HTTP_TIMEOUT_SECONDS := 15.0
const MEDIA_TIMEOUT_SECONDS := 20.0
const IMAGE_TIMEOUT_SECONDS := 15.0
const MODEL_TIMEOUT_SECONDS := 120.0
const TRANSFER_TIMEOUT_SECONDS := 180.0
const PROBE_TIMEOUT_SECONDS := 5.0
const DEFAULT_MAX_BODY_BYTES := 8 * 1024 * 1024
const ACCOUNT_MAX_BODY_BYTES := 64 * 1024
const AGREEMENT_MAX_BODY_BYTES := 1024 * 1024
const MEDIA_JSON_MAX_BODY_BYTES := 1024 * 1024
const MEDIA_MAX_BODY_BYTES := 16 * 1024 * 1024
const TRANSFER_JSON_MAX_BODY_BYTES := 4 * 1024 * 1024
const TRANSFER_MAX_DOWNLOAD_BYTES := 1024 * 1024 * 1024
const TRANSFER_MEMORY_LIMIT_BYTES := 64 * 1024 * 1024
const TLS_MAX_BUNDLE_BYTES := 2 * 1024 * 1024
const AVATAR_RETRY_DELAYS_MS := [10000, 30000, 120000]
const HISTORY_RETRY_DELAY_SECONDS := 1.0
const DNS_TIMEOUT_MS := 5000
const TCP_TIMEOUT_MS := 5000
const TLS_TIMEOUT_MS := 8000
const WS_TIMEOUT_MS := 10000
const CERT_TIMEOUT_MS := 5000

static var timeout_profile := "standard"

static func set_timeout_profile(profile: String) -> void:
	if profile in ["standard", "weak"]:
		timeout_profile = profile

static func get_timeout_profile() -> String:
	return timeout_profile

static func timeouts_for_profile(profile: String) -> Dictionary:
	var factor := 2.5 if profile == "weak" else 1.0
	return {"http": DEFAULT_HTTP_TIMEOUT_SECONDS * factor,
		"media": MEDIA_TIMEOUT_SECONDS * factor, "image": IMAGE_TIMEOUT_SECONDS * factor,
		"model": MODEL_TIMEOUT_SECONDS * factor, "probe": PROBE_TIMEOUT_SECONDS * factor,
		"dns_ms": int(DNS_TIMEOUT_MS * factor), "tcp_ms": int(TCP_TIMEOUT_MS * factor),
		"tls_ms": int(TLS_TIMEOUT_MS * factor), "ws_ms": int(WS_TIMEOUT_MS * factor),
		"cert_ms": int(CERT_TIMEOUT_MS * factor)}

static func effective_timeout_seconds(standard_seconds: float) -> float:
	return standard_seconds * (2.5 if timeout_profile == "weak" else 1.0)

static func effective_timeout_ms(standard_ms: int) -> int:
	return int(effective_timeout_seconds(float(standard_ms)))

static func http_timeout_seconds() -> float:
	return effective_timeout_seconds(DEFAULT_HTTP_TIMEOUT_SECONDS)

static func media_timeout_seconds() -> float:
	return effective_timeout_seconds(MEDIA_TIMEOUT_SECONDS)

static func image_timeout_seconds() -> float:
	return effective_timeout_seconds(IMAGE_TIMEOUT_SECONDS)

static func model_timeout_seconds() -> float:
	return effective_timeout_seconds(MODEL_TIMEOUT_SECONDS)

static func probe_timeout_seconds() -> float:
	return effective_timeout_seconds(PROBE_TIMEOUT_SECONDS)
