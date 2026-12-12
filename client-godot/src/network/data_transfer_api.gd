extends Node
## 聊天与记忆迁移 HTTP 客户端：Bearer 鉴权、禁止重定向、只接受受控业务结果。

const Character = preload("res://src/domain/character.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const TransferFiles = preload("res://src/storage/transfer_files.gd")
const TransferFileAccess = preload("res://src/storage/transfer_file_access.gd")
const LogSchema = preload("res://src/logging/log_schema.gd")
const LogEvents = preload("res://src/logging/log_events.gd")

const MAX_JSON_BYTES := Defaults.TRANSFER_JSON_MAX_BODY_BYTES
const MAX_DOWNLOAD_BYTES := Defaults.TRANSFER_MAX_DOWNLOAD_BYTES
const READ_CHUNK_SIZE := 256 * 1024
const CHUNKS_PER_FRAME := 8
const PROGRESS_STEP := 1024 * 1024
const SCOPES: Array[String] = ["all", "chat", "memory"]
const FORMATS: Array[String] = ["zip", "markdown", "txt"]
const SOURCE_FORMATS: Array[String] = [
	"auto", "native", "chatgpt", "sillytavern", "generic",
]
const IMPORT_MODES: Array[String] = ["merge", "replace"]
const CONTROLLED_FIELDS: Array[String] = [
	"success", "committed", "preview_id", "scope", "source_format", "counts",
	"warnings", "imported", "skipped", "backup_id", "failed_phase", "extraction",
	"code", "error", "rollback_error", "retryable",
]
const KEY_BYTES := "bytes"
const KEY_TOTAL := "total"
const KEY_REQUEST_SENT := "request_sent"
const PARTIAL_SUFFIX := ".part"
const UNKNOWN_TOTAL := -1
const MAX_ERROR_DETAIL_LENGTH := 200

signal transfer_completed(response: Dictionary)
## 下载进度：已写入 .part 的字节数与 Content-Length（未知时为 -1）。
signal progress_changed(downloaded: int, total: int)

var _logger: RefCounted
var _timeout: float
var _in_memory_limit: int
var _http: HTTPRequest
var _client: HTTPClient
var _download_requested := false
var _is_busy := false
var _is_cancelled := false
var _has_emitted := false
var _progress := {KEY_BYTES: 0, KEY_TOTAL: UNKNOWN_TOTAL}


func _init(
	logger: RefCounted,
	timeout: float = Defaults.TRANSFER_TIMEOUT_SECONDS,
	in_memory_limit: int = Defaults.TRANSFER_MEMORY_LIMIT_BYTES
) -> void:
	_logger = logger
	_timeout = Defaults.effective_timeout_seconds(maxf(timeout, 0.05))
	_in_memory_limit = maxi(in_memory_limit, 1)


func was_download_requested() -> bool:
	return _download_requested


func export_data_async(
	server: String,
	token: String,
	scope: String,
	format: String,
	destination: String,
	directory: bool = false
) -> Dictionary:
	_download_requested = false
	var prepared := _prepare(server, token)
	if not bool(prepared.get("ok", false)):
		return prepared
	if scope not in SCOPES:
		return _failure("INVALID_SCOPE", 0, "请选择有效的数据范围")
	if format not in FORMATS:
		return _failure("INVALID_FORMAT", 0, "导出格式无效")
	var prepared_data: Dictionary = prepared.get("data", {})
	var url: String = (
		str(prepared_data.get("base", ""))
		+ "/user/data/export?scope=" + scope.uri_encode()
		+ "&format=" + format.uri_encode()
	)
	return await _download_async(url, token, destination, directory)


func preview_import_file_async(
	server: String,
	token: String,
	path: String,
	options: Dictionary = {}
) -> Dictionary:
	var loaded := TransferFiles.read_upload(path, Callable(), _in_memory_limit)
	if not bool(loaded.get("ok", false)):
		return _failure(
			str(loaded.get("code", "SOURCE_UNREADABLE")),
			0,
			str(loaded.get("detail", "")),
			loaded.get("data", {}),
		)
	var loaded_data: Dictionary = loaded.get("data", {})
	var bytes: PackedByteArray = loaded_data.get("bytes", PackedByteArray())
	return await preview_import_bytes_async(server, token, bytes, options)


func preview_import_bytes_async(
	server: String,
	token: String,
	bytes: PackedByteArray,
	options: Dictionary = {}
) -> Dictionary:
	if bytes.size() > TransferFiles.MAX_UPLOAD_BYTES:
		return _failure(
			"UPLOAD_TOO_LARGE", 0,
			"迁移文件不能超过 %d MiB" % (TransferFiles.MAX_UPLOAD_BYTES >> 20),
		)
	if bytes.size() > _in_memory_limit:
		return _failure(
			"STREAMING_UPLOAD_UNSUPPORTED", 0,
			"当前 Godot 客户端只支持内存上传",
		)
	return await _preview_import_bytes_async(server, token, bytes, options)


func _preview_import_bytes_async(
	server: String,
	token: String,
	bytes: PackedByteArray,
	options: Dictionary = {}
) -> Dictionary:
	var prepared := _prepare(server, token)
	if not bool(prepared.get("ok", false)):
		return prepared
	var source_format := str(options.get("source_format", "auto"))
	var scope := str(options.get("scope", "all"))
	var character_id := str(options.get("character_id", Character.DEFAULT_ID))
	if source_format not in SOURCE_FORMATS:
		return _failure("INVALID_SOURCE_FORMAT", 0, "导入来源格式无效")
	if scope not in SCOPES:
		return _failure("INVALID_SCOPE", 0, "请选择有效的数据范围")
	if character_id.is_empty():
		return _failure("INVALID_CHARACTER", 0, "角色标识为空")
	var prepared_data: Dictionary = prepared.get("data", {})
	var url: String = (
		str(prepared_data.get("base", ""))
		+ "/user/data/import/preview?source_format="
		+ source_format.uri_encode()
		+ "&scope=" + scope.uri_encode()
		+ "&character_id=" + character_id.uri_encode()
	)
	var headers := PackedStringArray([
		"Authorization: Bearer " + token,
		"Content-Type: application/octet-stream",
	])
	var response: Dictionary = await _perform_async(
		url, headers, HTTPClient.METHOD_POST, bytes, true
	)
	if not bool(response.get("ok", false)):
		return response
	var data: Dictionary = response.get("data", {})
	var preview_id: Variant = data.get("preview_id")
	if not preview_id is String or str(preview_id).is_empty():
		return _business_failure("INVALID_RESPONSE", response, "预览响应缺少有效标识")
	if data.get("scope") not in SCOPES:
		return _business_failure("INVALID_RESPONSE", response, "预览响应缺少有效数据范围")
	return response


func commit_import_async(
	server: String,
	token: String,
	preview_id: String,
	mode: String = "merge",
	confirm_replace: bool = false,
	extract_memories: bool = false
) -> Dictionary:
	var prepared := _prepare(server, token)
	if not bool(prepared.get("ok", false)):
		return prepared
	if preview_id.is_empty():
		return _failure("INVALID_PREVIEW", 0, "请先重新预览要导入的文件")
	if mode not in IMPORT_MODES:
		return _failure("INVALID_MODE", 0, "导入模式无效")
	if mode == "replace" and not confirm_replace:
		return _failure("REPLACE_CONFIRMATION_REQUIRED", 0, "替换前必须明确确认")
	var body := JSON.stringify({
		"preview_id": preview_id,
		"mode": mode,
		"confirm_replace": confirm_replace,
		"extract_memories": extract_memories,
	})
	var headers := PackedStringArray([
		"Authorization: Bearer " + token,
		"Content-Type: application/json",
	])
	var prepared_data: Dictionary = prepared.get("data", {})
	var response: Dictionary = await _perform_async(
		str(prepared_data.get("base", "")) + "/user/data/import/commit",
		headers,
		HTTPClient.METHOD_POST,
		body.to_utf8_buffer(),
		true,
	)
	if not bool(response.get("ok", false)):
		return response
	var data: Dictionary = response.get("data", {})
	if (
		not data.get("success") is bool
		or bool(data.get("success")) != true
		or not data.get("committed") is bool
		or bool(data.get("committed")) != true
	):
		var code := "IMPORT_NOT_COMMITTED"
		var error: Variant = data.get("error")
		if error is String and not str(error).is_empty():
			code = str(error)
		else:
			var data_code: Variant = data.get("code")
			if data_code is String and not str(data_code).is_empty():
				code = str(data_code)
		return _business_failure(code, response, str(data.get("error", "导入未完成")))
	return response


func download_backup_async(
	server: String,
	token: String,
	backup_id: String,
	destination: String,
	directory: bool = false
) -> Dictionary:
	var prepared := _prepare(server, token)
	if not bool(prepared.get("ok", false)):
		return prepared
	if not _safe_backup_id(backup_id):
		return _failure("INVALID_BACKUP_ID", 0, "备份标识无效")
	var prepared_data: Dictionary = prepared.get("data", {})
	return await _download_async(
		str(prepared_data.get("base", "")) + "/user/data/backups/" + backup_id,
		token,
		destination,
		directory,
	)


func cancel() -> void:
	if not _is_busy:
		return
	_is_cancelled = true
	if _client != null:
		_client.close()
	if _http != null:
		_http.cancel_request()
	_emit(_failure("CANCELLED", 0, "操作已取消"))


func _exit_tree() -> void:
	cancel()


func _perform_async(
	url: String,
	headers: PackedStringArray,
	method: int,
	body: PackedByteArray,
	expect_json: bool
) -> Dictionary:
	var started := Time.get_ticks_usec()
	if _is_busy:
		return _log_http(method, url, started, _failure("BUSY", 0, "已有迁移请求正在进行"))
	if not is_inside_tree():
		return _log_http(method, url, started, _failure("NOT_READY", 0, "客户端尚未就绪"))
	_is_busy = true
	_is_cancelled = false
	_has_emitted = false
	var http := _open(expect_json)
	http.request_completed.connect(
		_on_http_request_completed.bind(http, expect_json)
	)
	var error := OK
	if method == HTTPClient.METHOD_GET:
		error = http.request(url, headers, HTTPClient.METHOD_GET)
	else:
		error = http.request_raw(url, headers, method, body)
	if error != OK:
		_release(http)
		_is_busy = false
		return _log_http(method, url, started, _failure("NETWORK_ERROR", 0, error_string(error)))
	var response: Dictionary = await transfer_completed
	_release(http)
	_is_busy = false
	if not is_inside_tree():
		return _failure("CANCELLED", 0, "客户端已离开场景树")
	return _log_http(method, url, started, response)


func _download_async(
	url: String, token: String, destination: String, directory: bool
) -> Dictionary:
	var started := Time.get_ticks_usec()
	if _is_busy:
		return _log_http(HTTPClient.METHOD_GET, url, started, _failure("BUSY", 0, "已有迁移请求正在进行"))
	if not is_inside_tree():
		return _log_http(HTTPClient.METHOD_GET, url, started, _failure("NOT_READY", 0, "客户端尚未就绪"))
	var target := _absolute_path(destination)
	if target.is_empty():
		return _log_http(HTTPClient.METHOD_GET, url, started, _failure("INVALID_DESTINATION", 0, "保存位置为空"))
	var parent := target.get_base_dir()
	if not TransferFileAccess.directory_exists(parent):
		return _log_http(HTTPClient.METHOD_GET, url, started, _failure("PARENT_MISSING", 0, "保存位置不存在"))
	if TransferFileAccess.target_exists(target):
		if directory:
			return _log_http(HTTPClient.METHOD_GET, url, started, _failure("DESTINATION_EXISTS", 0, "目录包的目标已存在，请选择新的目录名"))
	_is_busy = true
	_is_cancelled = false
	_has_emitted = false
	_progress = {KEY_BYTES: 0, KEY_TOTAL: UNKNOWN_TOTAL}
	var part := TransferFileAccess.allocate_sibling_temp_path(target, PARTIAL_SUFFIX)
	if part.is_empty():
		_is_busy = false
		return _log_http(HTTPClient.METHOD_GET, url, started, _failure("IO_ERROR", 0, "无法生成唯一的下载临时文件"))
	var response: Dictionary = await _stream_download_async(url, token, part)
	if not is_inside_tree():
		_remove_file(part)
		_is_busy = false
		return _failure("CANCELLED", 0, "客户端已离开场景树")
	if not bool(response.get("ok", false)):
		_remove_file(part)
		_is_busy = false
		return _log_http(HTTPClient.METHOD_GET, url, started, response)
	var response_data: Dictionary = response.get("data", {})
	response[KEY_BYTES] = response_data.get(KEY_BYTES, 0)
	if int(response.get(KEY_BYTES, 0)) <= 0 or not TransferFileAccess.exists(part):
		_remove_file(part)
		_is_busy = false
		return _log_http(
			HTTPClient.METHOD_GET,
			url,
			started,
			_failure(
				"INVALID_RESPONSE",
				int(response.get("status", 0)),
				"服务器未返回下载内容",
			),
		)
	var committed := TransferFiles.commit_download(
		part, target, directory, func(): return _is_cancelled
	)
	if not bool(committed.get("ok", false)):
		_remove_file(part)
		_is_busy = false
		return _log_http(
			HTTPClient.METHOD_GET,
			url,
			started,
			_failure(
				str(committed.get("code", "RENAME_FAILED")),
				int(response.get("status", 0)),
				str(committed.get("detail", "")),
				committed.get("data", {}),
			),
		)
	var data: Dictionary = committed.get("data", {}).duplicate(true)
	data[KEY_BYTES] = response.get(KEY_BYTES, 0)
	_is_busy = false
	return _log_http(
		HTTPClient.METHOD_GET,
		url,
		started,
		_ok(data, int(response.get("status", 0))),
	)


func _log_http(method: int, url: String, started_usec: int, response: Dictionary) -> Dictionary:
	var raw_data: Variant = response.get("data", {})
	var data_bytes: int = int(raw_data.get("bytes", 0)) if raw_data is Dictionary else 0
	var byte_count := int(response.get("bytes", data_bytes))
	LogEvents.record_http_request(
		_logger,
		response,
		int(response.get("status", 0)),
		byte_count,
		started_usec,
		LogSchema.new_trace_id("req"),
		LogSchema.get_route_for(url),
		LogEvents.get_http_method_name(method),
		LogSchema.get_origin_for(url),
	)
	return response


## HTTPClient 分块流式下载：正文直接写入 .part，绝不整包进内存。
## 支持 Content-Length 与 chunked（由 HTTPClient 解块），超时与取消逐轮检查。
func _stream_download_async(
	url: String, token: String, part: String
) -> Dictionary:
	var parsed := _split_url(url)
	if parsed.is_empty():
		return _failure("INVALID_SERVER", 0, "服务器地址无效")
	var http := HTTPClient.new()
	_client = http
	http.set_read_chunk_size(READ_CHUNK_SIZE)
	var is_secure := bool(parsed.get("secure", false))
	var tls: TLSOptions = TLSOptions.client() if is_secure else null
	var error := http.connect_to_host(
		str(parsed.get("host", "")), int(parsed.get("port", 0)), tls
	)
	if error != OK:
		return _download_failure(null, http, "NETWORK_ERROR", 0, error_string(error))
	var started := Time.get_ticks_msec()
	var connected := await _await_download_connected_async(http, started)
	if not bool(connected.get("ok", false)):
		return connected
	var headers := PackedStringArray(["Authorization: Bearer " + token])
	error = http.request(
		HTTPClient.METHOD_GET, str(parsed.get("path", "/")), headers
	)
	if error != OK:
		return _download_failure(null, http, "NETWORK_ERROR", 0, error_string(error))
	_download_requested = true
	var responded := await _await_download_response_async(http, started)
	if not bool(responded.get("ok", false)):
		return responded
	if _is_cancelled:
		return _download_failure(null, http, "CANCELLED", 0, "操作已取消")
	var missing_response := _missing_response_failure(http)
	if not missing_response.is_empty():
		return missing_response
	var status := http.get_response_code()
	var header_map := _header_map(http.get_response_headers_as_dictionary())
	var rejected := await _download_status_failure_async(http, started, status)
	if not rejected.is_empty():
		return rejected
	var declared := -1
	if header_map.get("content-length", "").is_valid_int():
		declared = int(header_map["content-length"])
	if declared > MAX_DOWNLOAD_BYTES:
		return _download_failure(
			null, http, "DOWNLOAD_TOO_LARGE", status, _download_limit_detail()
		)
	_progress = {KEY_BYTES: 0, KEY_TOTAL: declared}
	var file := TransferFileAccess.open_writer(part)
	if file == null:
		return _download_failure(null, http, "IO_ERROR", 0, "无法创建下载临时文件")
	var streamed := await _stream_download_body_async(http, file, status, declared, started)
	if not bool(streamed.get("ok", false)):
		return streamed
	return _finish_download(http, file, status, declared, int(streamed.get("received", 0)))


func _missing_response_failure(http: HTTPClient) -> Dictionary:
	if http.has_response():
		return {}
	var failed_status := http.get_status()
	http.close()
	_client = null
	if failed_status in [HTTPClient.STATUS_CANT_CONNECT, HTTPClient.STATUS_CANT_RESOLVE]:
		return _failure("NETWORK_ERROR", 0, "无法连接服务器")
	return _failure("NETWORK_ERROR", 0, "服务器未返回响应")


func _await_download_connected_async(http: HTTPClient, started: int) -> Dictionary:
	while true:
		if _is_cancelled:
			return _download_failure(null, http, "CANCELLED", 0, "操作已取消")
		if _timed_out(started):
			return _download_failure(null, http, "TIMEOUT", 0, "下载超时")
		var state := http.get_status()
		if state == HTTPClient.STATUS_CONNECTED:
			return {"ok": true}
		if state in [HTTPClient.STATUS_CANT_CONNECT, HTTPClient.STATUS_CANT_RESOLVE,
				HTTPClient.STATUS_CONNECTION_ERROR, HTTPClient.STATUS_TLS_HANDSHAKE_ERROR,
				HTTPClient.STATUS_DISCONNECTED]:
			return _download_failure(null, http, "NETWORK_ERROR", 0, "无法连接服务器")
		http.poll()
		if not is_inside_tree():
			return _download_failure(null, http, "CANCELLED", 0, "客户端已离开场景树")
		await get_tree().process_frame
		if not is_inside_tree():
			return _download_failure(null, http, "CANCELLED", 0, "客户端已离开场景树")
	return {"ok": true}


func _await_download_response_async(http: HTTPClient, started: int) -> Dictionary:
	while true:
		if _is_cancelled:
			return _download_failure(null, http, "CANCELLED", 0, "操作已取消")
		if _timed_out(started):
			return _download_failure(null, http, "TIMEOUT", 0, "下载超时")
		if http.get_status() != HTTPClient.STATUS_REQUESTING:
			return {"ok": true}
		http.poll()
		if not is_inside_tree():
			return _download_failure(null, http, "CANCELLED", 0, "客户端已离开场景树")
		await get_tree().process_frame
		if not is_inside_tree():
			return _download_failure(null, http, "CANCELLED", 0, "客户端已离开场景树")
	return {"ok": true}


func _download_status_failure_async(
	http: HTTPClient, started: int, status: int
) -> Dictionary:
	if status >= 300 and status < 400:
		return _download_failure(
			null, http, "REDIRECT_BLOCKED", status, "服务器返回了重定向，已拒绝跟随"
		)
	if status < 200 or status >= 300:
		var body := await _read_error_body_async(http, started)
		http.close()
		_client = null
		if _is_cancelled:
			return _failure("CANCELLED", 0, "操作已取消")
		if not bool(body.get("ok", false)):
			return body
		var body_data: Dictionary = body.get("data", {})
		var failure := _http_failure(
			status, body_data.get("bytes", PackedByteArray())
		)
		failure["status"] = status
		return failure
	return {}


func _stream_download_body_async(
	http: HTTPClient, file: FileAccess, status: int, declared: int, started: int
) -> Dictionary:
	var received := 0
	var last_emit := 0
	var chunks_this_frame := 0
	while http.get_status() == HTTPClient.STATUS_BODY:
		if _is_cancelled:
			return _download_failure(file, http, "CANCELLED", 0, "操作已取消")
		if _timed_out(started):
			return _download_failure(file, http, "TIMEOUT", 0, "下载超时")
		http.poll()
		var chunk := http.read_response_body_chunk()
		if chunk.is_empty():
			if not is_inside_tree():
				return _download_failure(file, http, "CANCELLED", 0, "客户端已离开场景树")
			await get_tree().process_frame
			if not is_inside_tree():
				return _download_failure(file, http, "CANCELLED", 0, "客户端已离开场景树")
			continue
		received += chunk.size()
		if received > MAX_DOWNLOAD_BYTES:
			return _download_failure(
				file, http, "DOWNLOAD_TOO_LARGE", status, _download_limit_detail()
			)
		file.store_buffer(chunk)
		if file.get_error() != OK:
			return _download_failure(file, http, "IO_ERROR", 0, "写入下载临时文件失败")
		_progress[KEY_BYTES] = received
		if received - last_emit >= PROGRESS_STEP:
			last_emit = received
			progress_changed.emit(received, declared)
		chunks_this_frame += 1
		if chunks_this_frame >= CHUNKS_PER_FRAME:
			chunks_this_frame = 0
			if not is_inside_tree():
				return _download_failure(file, http, "CANCELLED", 0, "客户端已离开场景树")
			await get_tree().process_frame
			if not is_inside_tree():
				return _download_failure(file, http, "CANCELLED", 0, "客户端已离开场景树")
	return {"ok": true, "received": received}


func _finish_download(
	http: HTTPClient, file: FileAccess, status: int, declared: int, received: int
) -> Dictionary:
	var finished_state := http.get_status()
	file.flush()
	var file_error: int = file.get_error()
	file.close()
	http.close()
	_client = null
	if _is_cancelled:
		return _failure("CANCELLED", 0, "操作已取消")
	if declared >= 0 and received != declared:
		return _failure("DOWNLOAD_INCOMPLETE", status, "下载内容不完整")
	if received == 0:
		return _failure("INVALID_RESPONSE", status, "服务器未返回下载内容")
	if finished_state in [HTTPClient.STATUS_CANT_CONNECT, HTTPClient.STATUS_CANT_RESOLVE,
			HTTPClient.STATUS_CONNECTION_ERROR]:
		return _failure("NETWORK_ERROR", status, "下载连接中断")
	if file_error != OK:
		return _failure("IO_ERROR", status, "下载文件写入失败")
	_progress[KEY_BYTES] = received
	progress_changed.emit(received, declared)
	return _ok({"bytes": received}, status)


func _download_failure(
	file: FileAccess, http: HTTPClient, code: String, status: int, detail: String
) -> Dictionary:
	if file != null:
		file.close()
	http.close()
	_client = null
	return _failure(code, status, detail)


static func _download_limit_detail() -> String:
	return "下载内容超过 %d MiB 上限" % (MAX_DOWNLOAD_BYTES >> 20)


func _read_error_body_async(http: HTTPClient, started: int) -> Dictionary:
	var body := PackedByteArray()
	while http.get_status() == HTTPClient.STATUS_BODY:
		if _is_cancelled:
			return _failure("CANCELLED", 0, "操作已取消")
		if _timed_out(started):
			return _failure("TIMEOUT", 0, "下载超时")
		http.poll()
		var chunk := http.read_response_body_chunk()
		if chunk.is_empty():
			if not is_inside_tree():
				return _failure("CANCELLED", 0, "客户端已离开场景树")
			await get_tree().process_frame
			if not is_inside_tree():
				return _failure("CANCELLED", 0, "客户端已离开场景树")
			continue
		if body.size() + chunk.size() > MAX_JSON_BYTES:
			return _failure("HTTP_ERROR", http.get_response_code(), "错误响应过大")
		body.append_array(chunk)
		if not is_inside_tree():
			return _failure("CANCELLED", 0, "客户端已离开场景树")
		await get_tree().process_frame
		if not is_inside_tree():
			return _failure("CANCELLED", 0, "客户端已离开场景树")
	return _ok({"bytes": body})


func _timed_out(started: int) -> bool:
	return Time.get_ticks_msec() - started > int(_timeout * 1000.0)


static func _header_map(headers: Dictionary) -> Dictionary:
	var result := {}
	for key in headers:
		result[str(key).to_lower()] = str(headers[key])
	return result


## 把规范化后的基础地址拆成 HTTPClient 需要的主机、端口与路径。
static func _split_url(url: String) -> Dictionary:
	var is_secure := false
	var rest := ""
	if url.begins_with("https://"):
		is_secure = true
		rest = url.substr(8)
	elif url.begins_with("http://"):
		rest = url.substr(7)
	else:
		return {}
	var slash := rest.find("/")
	var authority := rest if slash < 0 else rest.left(slash)
	var path := "/" if slash < 0 else rest.substr(slash)
	var host := authority
	var port := (
		ServerAddress.DEFAULT_HTTPS_PORT
		if is_secure
		else ServerAddress.DEFAULT_HTTP_PORT
	)
	if authority.begins_with("["):
		var closed := authority.find("]")
		if closed < 0:
			return {}
		host = authority.substr(1, closed - 1)
		var after := authority.substr(closed + 1)
		if after.begins_with(":"):
			if not after.substr(1).is_valid_int():
				return {}
			port = int(after.substr(1))
	else:
		var colon := authority.rfind(":")
		if colon >= 0:
			if not authority.substr(colon + 1).is_valid_int():
				return {}
			host = authority.left(colon)
			port = int(authority.substr(colon + 1))
	if host.is_empty() or port < 1 or port > 65535:
		return {}
	return {
		"host": host,
		"port": port,
		"path": path,
		"secure": is_secure,
	}


func _open(expect_json: bool) -> HTTPRequest:
	var http := HTTPRequest.new()
	http.timeout = _timeout
	http.max_redirects = 0
	http.body_size_limit = MAX_JSON_BYTES if expect_json else 0
	_http = http
	add_child(http)
	return http


func _release(http: HTTPRequest) -> void:
	if _http == http:
		_http = null
	if is_instance_valid(http):
		http.queue_free()


func _on_http_request_completed(
	result: int,
	status: int,
	_headers: PackedStringArray,
	body: PackedByteArray,
	http: HTTPRequest,
	expect_json: bool
) -> void:
	if _http != http:
		return
	var response: Dictionary
	if result != HTTPRequest.RESULT_SUCCESS:
		response = _failure(
			"TIMEOUT" if result == HTTPRequest.RESULT_TIMEOUT else "NETWORK_ERROR",
			status,
			error_string(result),
		)
	elif status >= 300 and status < 400:
		response = _failure("REDIRECT_BLOCKED", status, "服务器返回了重定向，已拒绝跟随")
	elif status < 200 or status >= 300:
		response = _http_failure(status, body)
	elif not expect_json:
		response = _ok({}, status)
		response[KEY_BYTES] = http.get_downloaded_bytes()
	else:
		response = _json_success(status, body)
	response["status"] = status
	_emit(response)


func _emit(response: Dictionary) -> void:
	if _has_emitted:
		return
	_has_emitted = true
	transfer_completed.emit(response)


func _json_success(status: int, body: PackedByteArray) -> Dictionary:
	var parsed: Variant = _parse_json(body)
	if not parsed is Dictionary:
		return _failure("INVALID_RESPONSE", status, "服务器返回的数据格式无效")
	return _ok(parsed, status)


func _http_failure(status: int, body: PackedByteArray) -> Dictionary:
	var code := "HTTP_ERROR"
	if status == 401 or status == 403:
		code = "AUTH_REJECTED"
	elif status == 409:
		code = "TRANSFER_CONFLICT"
	var response := _failure(code, status, "")
	var parsed: Variant = _parse_json(body)
	if parsed is Dictionary:
		var detail: Variant = parsed.get("detail")
		if detail is Dictionary:
			var response_data: Dictionary = response.get("data", {})
			_copy_controlled(detail, response_data)
			if detail.get("code") is String:
				response["detail"] = str(detail.get("code")).left(
					MAX_ERROR_DETAIL_LENGTH
				)
		elif detail is String:
			response["detail"] = detail.left(MAX_ERROR_DETAIL_LENGTH)
		var response_data: Dictionary = response.get("data", {})
		_copy_controlled(parsed, response_data)
		if (
			str(response.get("detail", "")).is_empty()
			and response_data.get("code") is String
		):
			response["detail"] = str(
				response_data.get("code")
			).left(MAX_ERROR_DETAIL_LENGTH)
	var final_data: Dictionary = response.get("data", {})
	if final_data.get("code") is String:
		response["error_code"] = str(final_data.get("code"))
	return response


func _business_failure(code: String, response: Dictionary, detail: String) -> Dictionary:
	var failure := _failure(
		code,
		int(response.get("status", 0)),
		detail,
		_controlled(response.get("data", {})),
	)
	failure["error_code"] = code
	return failure


func _copy_controlled(source: Dictionary, destination: Dictionary) -> void:
	for field in CONTROLLED_FIELDS:
		if source.has(field):
			destination[field] = source[field]


func _controlled(source: Dictionary) -> Dictionary:
	var result := {}
	_copy_controlled(source, result)
	if source.get("detail") is Dictionary:
		_copy_controlled(source.get("detail", {}), result)
	return result


func _parse_json(body: PackedByteArray) -> Variant:
	if body.is_empty():
		return null
	var parser := JSON.new()
	if parser.parse(body.get_string_from_utf8()) != OK:
		return null
	return parser.data


func _prepare(server: String, token: String) -> Dictionary:
	if token.is_empty():
		return _failure("NOT_LOGGED_IN", 0, "请先登录后再迁移数据")
	var base := ServerAddress.normalize(server)
	if base.is_empty():
		return _failure("INVALID_SERVER", 0, "服务器地址无效")
	if not ServerAddress.allows_insecure(base):
		return _failure("INSECURE_SERVER", 0, "非本机地址必须使用 HTTPS")
	return _ok({"base": base})


static func _safe_backup_id(value: String) -> bool:
	if value.is_empty():
		return false
	for index in value.length():
		var character := value[index]
		if not (
			(character >= "a" and character <= "z")
			or (character >= "A" and character <= "Z")
			or (character >= "0" and character <= "9")
			or character == "_"
			or character == "-"
		):
			return false
	return true


static func _absolute_path(path: String) -> String:
	if path.begins_with("user://") or path.begins_with("res://"):
		return ProjectSettings.globalize_path(path)
	return path


static func _remove_file(path: String) -> void:
	TransferFileAccess.remove(path)


static func _ok(data: Dictionary = {}, status: int = 0) -> Dictionary:
	return {"ok": true, "code": "OK", "status": status, "detail": "", "data": data}


static func _failure(code: String, status: int = 0, detail: String = "", data: Dictionary = {}) -> Dictionary:
	return {"ok": false, "code": code, "status": status, "detail": detail, "data": data}
