extends RefCounted
## 按账号保存未发送的界面草稿；文字与图片分文件，写入走原子替换。

const AtomicFileWriter = preload("res://src/storage/atomic_file_writer.gd")
const LogEvents = preload("res://src/logging/log_events.gd")
const Schema = preload("res://src/logging/log_schema.gd")

const VERSION := 1
const KEY_VERSION := "version"
const KEY_TEXTS := "texts"
const KEY_ATTACHMENTS := "attachments"
const KEY_MIME := "mime"
const OP_SAVE := "draft_save"
const OP_CLEAR := "draft_clear"
const OP_IMAGE_SAVE := "draft_image_save"
const OP_IMAGE_CLEAR := "draft_image_clear"
const OP_LOAD := "draft_load"
const CODE_WRITE_FAILED := "CACHE_WRITE_FAILED"
const CODE_INVALID_JSON := "INVALID_JSON"
const CODE_IMAGE_MISSING := "IMAGE_MISSING"
const MAX_CACHED_DOCUMENTS := 32

var _root: String
var _logger: RefCounted
var _documents: Dictionary = {}


func _init(root: String, logger: RefCounted) -> void:
	_root = root
	_logger = logger


func read_text(scope: String, key: String) -> String:
	if scope.is_empty() or key.is_empty():
		return ""
	var texts: Dictionary = _load(scope).get(KEY_TEXTS, {})
	var value: Variant = texts.get(key, "")
	return value if value is String else ""


func write_text(scope: String, key: String, text: String) -> Error:
	if scope.is_empty():
		return OK
	if key.is_empty():
		return ERR_INVALID_PARAMETER
	var document := _load(scope)
	var texts: Dictionary = document.get(KEY_TEXTS, {})
	if text.strip_edges().is_empty():
		if not texts.has(key):
			return OK
		texts.erase(key)
	else:
		texts[key] = text
	document[KEY_TEXTS] = texts
	return _save(scope, document, OP_SAVE, key)


func clear_text(scope: String, key: String) -> Error:
	if scope.is_empty():
		return OK
	if key.is_empty():
		return ERR_INVALID_PARAMETER
	var document := _load(scope)
	var texts: Dictionary = document.get(KEY_TEXTS, {})
	if not texts.has(key):
		return OK
	texts.erase(key)
	document[KEY_TEXTS] = texts
	return _save(scope, document, OP_CLEAR, key)


func read_attachment(scope: String, key: String) -> Dictionary:
	if scope.is_empty() or key.is_empty():
		return {}
	var document := _load(scope)
	var attachments: Dictionary = document.get(KEY_ATTACHMENTS, {})
	var meta: Variant = attachments.get(key)
	if not meta is Dictionary:
		return {}
	var file := FileAccess.open(_attachment_path(scope, key), FileAccess.READ)
	if file == null:
		return _discard_missing_attachment(scope, document, key)
	var bytes := file.get_buffer(file.get_length())
	file.close()
	if bytes.is_empty():
		return _discard_missing_attachment(scope, document, key)
	return {"ok": true, "bytes": bytes, "mime": str(meta.get(KEY_MIME, ""))}


func write_attachment(scope: String, key: String, bytes: PackedByteArray, mime: String) -> Error:
	if scope.is_empty():
		return OK
	if key.is_empty() or bytes.is_empty() or mime.is_empty():
		return ERR_INVALID_PARAMETER
	var error := AtomicFileWriter.write_bytes(_attachment_path(scope, key), bytes)
	if error != OK:
		_log_failure(OP_IMAGE_SAVE, CODE_WRITE_FAILED, "待发送图片写入失败")
		return error
	var document := _load(scope)
	var attachments: Dictionary = document.get(KEY_ATTACHMENTS, {})
	attachments[key] = {KEY_MIME: mime}
	document[KEY_ATTACHMENTS] = attachments
	return _save(scope, document, OP_IMAGE_SAVE, key)


func clear_attachment(scope: String, key: String) -> Error:
	if scope.is_empty():
		return OK
	if key.is_empty():
		return ERR_INVALID_PARAMETER
	var document := _load(scope)
	var removed := _remove_attachment(scope, document, key, true)
	return _save(scope, document, OP_IMAGE_CLEAR, key) if removed else OK


func _load(scope: String) -> Dictionary:
	var id := _scope_id(scope)
	if _documents.has(id):
		return _documents[id].duplicate(true)
	var document := {KEY_VERSION: VERSION, KEY_TEXTS: {}, KEY_ATTACHMENTS: {}}
	var path := _document_path(scope)
	if FileAccess.file_exists(path):
		var parser := JSON.new()
		var parsed := parser.parse(FileAccess.get_file_as_string(path)) == OK
		if parsed and parser.data is Dictionary and int(parser.data.get(KEY_VERSION, 0)) == VERSION:
			var texts: Variant = parser.data.get(KEY_TEXTS, {})
			var attachments: Variant = parser.data.get(KEY_ATTACHMENTS, {})
			if texts is Dictionary:
				document[KEY_TEXTS] = texts.duplicate(true)
			if attachments is Dictionary:
				document[KEY_ATTACHMENTS] = attachments.duplicate(true)
		else:
			_log_failure(OP_LOAD, CODE_INVALID_JSON, "草稿文件损坏，已忽略")
	_cache_document(id, document)
	return document


func _save(scope: String, document: Dictionary, operation: String, _key: String) -> Error:
	var id := _scope_id(scope)
	var candidate := document.duplicate(true)
	var texts: Dictionary = candidate.get(KEY_TEXTS, {})
	var attachments: Dictionary = candidate.get(KEY_ATTACHMENTS, {})
	if texts.is_empty() and attachments.is_empty():
		var path := _document_path(scope)
		var remove_error := OK
		if FileAccess.file_exists(path):
			remove_error = DirAccess.remove_absolute(path)
		if remove_error == OK:
			_documents.erase(id)
		else:
			_log_failure(operation, CODE_WRITE_FAILED, "空草稿文件清理失败")
		return remove_error
	candidate[KEY_VERSION] = VERSION
	var error := AtomicFileWriter.write_text(_document_path(scope), JSON.stringify(candidate))
	if error != OK:
		_log_failure(operation, CODE_WRITE_FAILED, "草稿写入失败")
	else:
		_cache_document(id, candidate)
	return error


func _discard_missing_attachment(scope: String, document: Dictionary, key: String) -> Dictionary:
	_remove_attachment(scope, document, key, false)
	var error := _save(scope, document, OP_IMAGE_CLEAR, key)
	if error != OK:
		_log_failure(OP_IMAGE_CLEAR, CODE_WRITE_FAILED, error_string(error))
	return {"ok": false, "code": CODE_IMAGE_MISSING}


func _remove_attachment(scope: String, document: Dictionary, key: String, should_delete_file: bool) -> bool:
	var attachments: Dictionary = document.get(KEY_ATTACHMENTS, {})
	var removed := attachments.has(key)
	if removed:
		attachments.erase(key)
		document[KEY_ATTACHMENTS] = attachments
	if should_delete_file:
		var path := _attachment_path(scope, key)
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(path)
	return removed


func _scope_id(scope: String) -> String:
	return scope.sha256_text()


func _cache_document(id: String, document: Dictionary) -> void:
	if not _documents.has(id) and _documents.size() >= MAX_CACHED_DOCUMENTS:
		var oldest_id: Variant = _documents.keys()[0]
		_documents.erase(oldest_id)
	_documents[id] = document.duplicate(true)


func _document_path(scope: String) -> String:
	return _root.path_join(_scope_id(scope) + ".json")


func _attachment_path(scope: String, key: String) -> String:
	return _root.path_join(_scope_id(scope)).path_join(key.sha256_text() + ".image")


func _log_failure(operation: String, code: String, detail: String) -> void:
	var started := Time.get_ticks_usec()
	LogEvents.record_file_transaction(
		_logger, "app", operation, Schema.new_transaction_id(), false, started, code,
		{"detail": detail}
	)
