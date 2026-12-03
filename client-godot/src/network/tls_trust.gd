extends RefCounted
## TLS 信任源快照：记录引擎实际会使用的 CA 配置，不修改或绕过信任链。

const Defaults = preload("res://src/network/network_defaults.gd")
const CaBundleReader = preload("res://src/network/ca_bundle_reader.gd")
const LogSchema = preload("res://src/logging/log_schema.gd")

const OVERRIDE_SETTING := "network/tls/certificate_bundle_override"
const PEM_MARKER := "-----BEGIN CERTIFICATE-----"
const R46_LABEL := "Sectigo Public Server Authentication Root R46"
const MAX_BUNDLE_BYTES := Defaults.TLS_MAX_BUNDLE_BYTES
const MAX_BUNDLE_PATH_LENGTH := 128
const SYSTEM_TRUST_CERT_COUNT_UNKNOWN := -1


static func create_snapshot(reader: CaBundleReader) -> Dictionary:
	var path := str(
		ProjectSettings.get_setting(OVERRIDE_SETTING, "")
	).strip_edges()
	var result := _empty_snapshot(path)
	if path.is_empty():
		return result
	var probe: Dictionary = reader.read(path) if reader != null else {}
	result["bundle_present"] = bool(
		probe.get(CaBundleReader.KEY_PRESENT, false)
	)
	if not bool(result.get("bundle_present", false)):
		return result
	_inspect_bundle(probe, result)
	return result


static func get_event_fields(reader: CaBundleReader) -> Dictionary:
	var started := Time.get_ticks_usec()
	var data := create_snapshot(reader)
	var code := _code_for(data)
	return {
		"operation": "tls_trust_snapshot",
		"outcome": "success" if code == "OK" else "failure",
		"duration_ms": int(
			(Time.get_ticks_usec() - started) / 1000.0
		),
		"phase": "complete" if code == "OK" else "failed",
		"code": code,
		"detail": _detail(data),
		"data": data,
	}


static func _empty_snapshot(path: String) -> Dictionary:
	var has_override := not path.is_empty()
	return {
		"trust_source": "bundle_override" if has_override else "system_or_builtin",
		"bundle_path": LogSchema.sanitize_text(path, MAX_BUNDLE_PATH_LENGTH),
		"bundle_present": false,
		"bundle_loaded": false,
		"bundle_cert_count": 0 if has_override else SYSTEM_TRUST_CERT_COUNT_UNKNOWN,
		"bundle_has_r46": false,
		"bundle_sha256": "",
		"bundle_error": "",
	}


static func _inspect_bundle(probe: Dictionary, result: Dictionary) -> void:
	var bytes: PackedByteArray = probe.get(
		CaBundleReader.KEY_BYTES, PackedByteArray()
	)
	if bytes.is_empty():
		return
	if bytes.size() > MAX_BUNDLE_BYTES:
		result["bundle_error"] = "TLS_BUNDLE_TOO_LARGE"
		return
	var text := bytes.get_string_from_utf8()
	result["bundle_cert_count"] = text.count(PEM_MARKER)
	result["bundle_has_r46"] = text.contains(R46_LABEL)
	result["bundle_sha256"] = _sha256_prefix(bytes)
	result["bundle_loaded"] = bool(
		probe.get(CaBundleReader.KEY_LOADED, false)
	)


static func _code_for(data: Dictionary) -> String:
	if str(data.get("trust_source", "")) != "bundle_override":
		return "OK"
	var bundle_error := str(data.get("bundle_error", ""))
	if not bundle_error.is_empty():
		return bundle_error
	if not bool(data.get("bundle_present", false)):
		return "TLS_BUNDLE_MISSING"
	if not bool(data.get("bundle_loaded", false)):
		return "TLS_BUNDLE_INVALID"
	return "OK"


static func _detail(data: Dictionary) -> String:
	var source := str(data.get("trust_source", "unknown"))
	if source != "bundle_override":
		return "trust_source=%s; root_store_count=unknown" % source
	return (
		"trust_source=bundle_override; bundle=%s; present=%s; loaded=%s; "
		+ "certs=%d; r46=%s; sha256=%s"
	) % [
		str(data.get("bundle_path", "")),
		bool(data.get("bundle_present", false)),
		bool(data.get("bundle_loaded", false)),
		int(data.get("bundle_cert_count", 0)),
		bool(data.get("bundle_has_r46", false)),
		str(data.get("bundle_sha256", "")),
	]


static func _sha256_prefix(bytes: PackedByteArray) -> String:
	var context := HashingContext.new()
	context.start(HashingContext.HASH_SHA256)
	context.update(bytes)
	return context.finish().hex_encode().left(16)
