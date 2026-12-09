extends RefCounted
## Python 桌面客户端定位器：只读目录指纹与媒体索引，不写源磁盘、不解密凭据。
## 目录判据不依赖 exe 文件名，允许用户重命名程序或选择旧版本目录。
## 旧客户端把媒体留在 temp/；新版客户端把消息与媒体放在
## %LOCALAPPDATA%/AgentLuo/desktop-cache/<scope digest>/，这里只读 settings.epoch
## 与 media 表，复制一份临时库供 SQLite 打开，源库源文件保持不变。

const Character = preload("res://src/domain/character.gd")

const CONFIG_RELATIVE := "config/config.json"
const ACCOUNT_RELATIVE := "temp/user.json"
const AUDIO_RELATIVE := "temp/tts_output"
const IMAGES_RELATIVE := "temp/images"
const IMAGE_EXTENSIONS: Array[String] = ["png", "jpg", "jpeg", "webp", "gif", "bmp"]
const UUID_PATTERN := "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"
const CONFIG_LIMIT := 512 * 1024
const ACCOUNT_LIMIT := 64 * 1024
const COPY_CHUNK_BYTES := 1024 * 1024

const CACHE_DATABASE := "cache.db"
const CACHE_MEDIA_RELATIVE := "media"
const CACHE_APPLICATION := "AgentLuo"
const CACHE_VARIANT := "desktop-cache"
const CACHE_AUDIO_EXTENSIONS: Array[String] = ["wav", "m4a"]
const CACHE_IMAGE_EXTENSIONS: Array[String] = ["png", "jpg", "jpeg", "webp", "gif", "bmp"]
const CACHE_PURPOSES: Array[String] = ["image", "user_audio", "assistant_tts"]
const CACHE_COPY_SUFFIXES: Array[String] = ["", "-wal", "-shm"]

## Python `json.dumps` 转义所需的字符边界；提前初始化，避免工作线程首次调用竞态。
const ASCII_QUOTE := 0x22
const ASCII_BACKSLASH := 0x5c
const ASCII_BACKSPACE := 0x08
const ASCII_FORM_FEED := 0x0c
const ASCII_LINE_FEED := 0x0a
const ASCII_CARRIAGE_RETURN := 0x0d
const ASCII_TAB := 0x09
const ASCII_PRINTABLE_MIN := 0x20
const ASCII_PRINTABLE_MAX := 0x7e
const UNICODE_BMP_MAX := 0xffff
const SURROGATE_OFFSET_BASE := 0x10000
const HIGH_SURROGATE_BASE := 0xd800
const LOW_SURROGATE_BASE := 0xdc00
const SURROGATE_MASK := 0x3ff
const SURROGATE_SHIFT := 10

static var _uuid := RegEx.create_from_string(UUID_PATTERN)


static func is_uuid(value: String) -> bool:
	return _uuid.search(value) != null


## 接受 exe 路径或客户端目录；返回规范化后的数据根。
static func _normalize_root(path: String) -> String:
	var value := path.strip_edges().replace("\\", "/").trim_suffix("/")
	if value.is_empty():
		return ""
	if DirAccess.dir_exists_absolute(value):
		return value.simplify_path()
	return value.get_base_dir().simplify_path()


static func inspect_target(path: String, session: Dictionary = {}) -> Dictionary:
	var root := _normalize_root(path)
	if root.is_empty() or not DirAccess.dir_exists_absolute(root):
		return _result(false, "TARGET_MISSING", {"root": root})
	if bool(_fingerprint(root).get("ok", false)):
		return _legacy_result(root)
	var cache_root := _resolve_cache_root(path, session)
	if not cache_root.is_empty():
		return _cache_result(cache_root, session)
	return _result(false, "TARGET_INVALID", {"root": root})


## 目录里所有「文件名就是 UUID」的 wav：id → 绝对路径。
static func build_audio_index(directory: String) -> Dictionary:
	var entries: Dictionary = {}
	if not DirAccess.dir_exists_absolute(directory):
		return entries
	for name in DirAccess.get_files_at(directory):
		if not name.to_lower().ends_with(".wav"):
			continue
		var id := name.get_basename()
		if is_uuid(id):
			entries[id.to_lower()] = directory.path_join(name)
	return entries


## 只收能按消息 UUID 对齐、且 Godot 可解码的历史图片。
static func build_image_index(directory: String) -> Dictionary:
	var data := _scan_images(directory)
	var index: Dictionary = data.get("index", {})
	return index


static func find_audio(directory: String, id: String) -> String:
	if not is_uuid(id):
		return ""
	for candidate in [id, id.to_lower()]:
		var path := directory.path_join(candidate + ".wav")
		if FileAccess.file_exists(path):
			return path
	return ""


static func find_image(directory: String, id: String) -> String:
	if not is_uuid(id):
		return ""
	for candidate in [id, id.to_lower()]:
		for extension in IMAGE_EXTENSIONS:
			for suffix in [extension, extension.to_upper()]:
				var path := directory.path_join(candidate + "." + suffix)
				if FileAccess.file_exists(path):
					return path
	return ""


## 只读账号字段：不回传 token，也不触碰 DPAPI 密文。
static func resolve_account(root: String) -> Dictionary:
	var data := _read_json(root.path_join(ACCOUNT_RELATIVE), ACCOUNT_LIMIT)
	var username := ""
	var username_value: Variant = data.get("username")
	if username_value is String:
		username = str(username_value).strip_edges()
	var server := ""
	var server_value: Variant = data.get("server_url")
	if server_value is String:
		server = str(server_value).strip_edges()
	if server.is_empty():
		server = _configured_base_url(root)
	return {
		"username": username,
		"server_url": _expand_env(server),
		"available": not username.is_empty() or not server.is_empty(),
	}


## Python LocalChatCache 的目录名：json.dumps(scope, sort_keys=True) 的 sha256。
## Python 默认分隔符是 ", " 与 ": "，并且 ensure_ascii=True；
## 不能用 Godot 的 JSON.stringify（它输出紧凑文本且保留 UTF-8）。
static func _scope_digest(
	server: String, user_id: String, character_id: String = Character.DEFAULT_ID
) -> String:
	var character := character_id.strip_edges()
	if character.is_empty():
		character = Character.DEFAULT_ID
	var text := '{"character_id": %s, "server": %s, "user_id": %s}' % [
		_python_quote(character), _python_quote(_rstrip_slash(server)), _python_quote(user_id),
	]
	return text.sha256_text()


static func _is_cache_root(root: String) -> bool:
	return (
		FileAccess.file_exists(root.path_join(CACHE_DATABASE))
		and DirAccess.dir_exists_absolute(root.path_join(CACHE_MEDIA_RELATIVE))
	)


## 新版客户端的默认缓存父目录；通过隔离 LOCALAPPDATA / APPDATA 控制它。
static func _cache_parent() -> String:
	var base := OS.get_environment("LOCALAPPDATA")
	if base.is_empty():
		base = OS.get_environment("APPDATA")
	if base.is_empty():
		return ""
	return base.replace("\\", "/").trim_suffix("/").path_join(CACHE_APPLICATION).path_join(
		CACHE_VARIANT
	)


## 目标可以是 scope 目录本身、desktop-cache 父目录，或旧客户端的 exe/目录。
## 后两者按当前登录会话推导 digest 选择子目录；只有一个候选时允许返回它，
## 这样错账号的缓存仍能被识别并标出 mismatch，而不是直接判为无效目录。
static func _resolve_cache_root(path: String, session: Dictionary = {}) -> String:
	var root := _normalize_root(path)
	if root.is_empty() or not DirAccess.dir_exists_absolute(root):
		return ""
	if _is_cache_root(root):
		return root
	var parent := ""
	if root.get_file() == CACHE_VARIANT:
		parent = root
	elif root.get_base_dir().get_file() == CACHE_VARIANT:
		parent = root.get_base_dir()
	else:
		parent = _cache_parent()
	if parent.is_empty() or not DirAccess.dir_exists_absolute(parent):
		return ""
	return _select_cache_child(parent, session)


static func _legacy_result(root: String) -> Dictionary:
	var audio_dir := root.path_join(AUDIO_RELATIVE)
	var images_dir := root.path_join(IMAGES_RELATIVE)
	var audio := build_audio_index(audio_dir)
	var image_data := _scan_images(images_dir)
	return {
		"ok": true, "code": "OK", "root": root, "cache": false,
		"audio_dir": audio_dir, "images_dir": images_dir,
		"has_audio": DirAccess.dir_exists_absolute(audio_dir),
		"has_images": DirAccess.dir_exists_absolute(images_dir),
		"audio_count": audio.size(), "image_count": image_data.get("index", {}).size(),
		"unmatched_count": int(image_data.get("unmatched", 0)),
		"audio_index": audio, "image_index": image_data.get("index", {}),
		"account": resolve_account(root),
	}


static func _cache_result(root: String, session: Dictionary) -> Dictionary:
	var media_dir := root.path_join(CACHE_MEDIA_RELATIVE)
	var snapshot := _read_cache(root)
	if not bool(snapshot.get("ok", false)):
		return _result(false, str(snapshot.get("code", "SOURCE_UNREADABLE")), {
			"root": root, "cache": true,
		})
	var expected := _session_digest(session)
	var scope_mismatch := (
		not expected.is_empty()
		and root.get_file().to_lower() != expected.to_lower()
	)
	var account: Dictionary = {"username": "", "server_url": "", "available": false}
	if not scope_mismatch and session.get("username") is String:
		account = {
			"username": str(session.get("username", "")),
			"server_url": str(session.get("server", "")),
			"available": true,
		}
	var audio_index: Dictionary = snapshot.get("audio_index", {})
	var image_index: Dictionary = snapshot.get("image_index", {})
	return {
		"ok": true, "code": "OK", "root": root, "cache": true,
		"audio_dir": media_dir, "images_dir": media_dir,
		"has_audio": DirAccess.dir_exists_absolute(media_dir),
		"has_images": DirAccess.dir_exists_absolute(media_dir),
		"audio_count": audio_index.size(),
		"image_count": image_index.size(),
		"unmatched_count": int(snapshot.get("unmatched_count", 0)),
		"audio_index": audio_index, "image_index": image_index,
		"account": account,
		"cache_scope_mismatch": scope_mismatch,
	}


static func _select_cache_child(parent: String, session: Dictionary) -> String:
	var expected := _session_digest(session)
	if not expected.is_empty():
		var candidate := parent.path_join(expected)
		if _is_cache_root(candidate):
			return candidate
	var found: Array[String] = []
	for name in DirAccess.get_directories_at(parent):
		var candidate := parent.path_join(name)
		if _is_cache_root(candidate):
			found.append(candidate)
	if found.size() == 1:
		return found[0]
	return ""


static func _session_digest(session: Dictionary) -> String:
	var server := str(session.get("server", "")).strip_edges()
	var user_id := str(session.get("user_id", "")).strip_edges()
	if server.is_empty() or user_id.is_empty():
		return ""
	return _scope_digest(
		server, user_id, str(session.get("character_id", Character.DEFAULT_ID))
	)


static func _read_cache(root: String) -> Dictionary:
	var temporary := _copy_cache_database(root)
	if temporary.is_empty():
		return {"ok": false, "code": "SOURCE_UNREADABLE"}
	var data := _read_cache_copy(temporary, root.path_join(CACHE_MEDIA_RELATIVE))
	_remove_tree(temporary)
	return data


## 只把 cache.db / -wal / -shm 复制到临时目录再打开；
## 源库只被按字节读取，mtime 与内容都不变。WAL 未 checkpoint 时随 -wal 一起复制。
static func _copy_cache_database(root: String) -> String:
	var base := OS.get_temp_dir()
	if base.is_empty():
		return ""
	var temporary := base.path_join(
		"agentluo-cache-%d-%d" % [Time.get_ticks_usec(), randi()]
	)
	if DirAccess.make_dir_recursive_absolute(temporary) != OK:
		return ""
	for suffix in CACHE_COPY_SUFFIXES:
		var source := root.path_join(CACHE_DATABASE + suffix)
		if not FileAccess.file_exists(source):
			continue
		if not _copy_file(source, temporary.path_join(CACHE_DATABASE + suffix)):
			_remove_tree(temporary)
			return ""
	return temporary


static func _copy_file(source: String, target: String) -> bool:
	var input := FileAccess.open(source, FileAccess.READ)
	if input == null:
		return false
	var output := FileAccess.open(target, FileAccess.WRITE)
	if output == null:
		input.close()
		return false
	var remaining := input.get_length()
	while remaining > 0:
		var bytes := input.get_buffer(mini(COPY_CHUNK_BYTES, remaining))
		if bytes.is_empty():
			break
		if not output.store_buffer(bytes):
			break
		remaining -= bytes.size()
	input.close()
	output.flush()
	var error := output.get_error()
	output.close()
	if remaining != 0 or error != OK:
		DirAccess.remove_absolute(target)
		return false
	return true


## SQLite 是运行时可选依赖：ClassDB 只按名字取，缺失时返回 CACHE_UNAVAILABLE。
static func _read_cache_copy(temporary: String, media_root: String) -> Dictionary:
	if not ClassDB.class_exists("SQLite"):
		return {"ok": false, "code": "CACHE_UNAVAILABLE"}
	var db: Object = ClassDB.instantiate("SQLite")
	if db == null:
		return {"ok": false, "code": "CACHE_UNAVAILABLE"}
	db.path = temporary.path_join(CACHE_DATABASE)
	db.verbosity_level = 0
	if not db.open_db():
		return {"ok": false, "code": "SOURCE_UNREADABLE"}
	if not db.query("PRAGMA query_only=ON"):
		db.close_db()
		return {"ok": false, "code": "SOURCE_UNREADABLE"}
	var epoch := _cache_setting(db, "epoch")
	var empty: Dictionary = {
		"ok": true, "code": "OK",
		"audio_index": {}, "image_index": {}, "unmatched_count": 0,
	}
	if epoch.is_empty() or not _has_table(db, "media"):
		db.close_db()
		return empty
	if not db.query("SELECT uuid, purpose, epoch, path, last_used FROM media"):
		db.close_db()
		return empty
	var rows: Array = db.query_result.duplicate(true)
	var audio: Dictionary = {}
	var images: Dictionary = {}
	var fallback_tts: Dictionary = {}
	var unmatched := 0
	for row: Dictionary in rows:
		var source := _cache_row_source(row, media_root, epoch)
		unmatched += int(source.get("unmatched", 0))
		if source.has("purpose"):
			unmatched += _cache_row_store(row, source, epoch, images, audio, fallback_tts)
	_apply_fallback_audio(db, fallback_tts, audio)
	db.close_db()
	empty["audio_index"] = audio
	empty["image_index"] = images
	empty["unmatched_count"] = unmatched
	return empty


static func _cache_row_source(
	row: Dictionary, media_root: String, epoch: String
) -> Dictionary:
	var purpose := str(row.get("purpose", ""))
	if not purpose in CACHE_PURPOSES:
		return {}
	var uuid := str(row.get("uuid", ""))
	if not is_uuid(uuid):
		return {}
	var path := str(row.get("path", ""))
	var resolved := _safe_media_path(media_root, path)
	if resolved.is_empty():
		return {"unmatched": 1} if purpose == "image" else {}
	var extension := path.get_extension().to_lower()
	if purpose == "image":
		if not extension in CACHE_IMAGE_EXTENSIONS:
			if str(row.get("epoch", "")) == epoch:
				return {"unmatched": 1}
			return {}
	elif not extension in CACHE_AUDIO_EXTENSIONS:
		return {}
	return {"purpose": purpose, "uuid": uuid, "path": resolved}


static func _cache_row_store(
	row: Dictionary,
	source: Dictionary,
	epoch: String,
	images: Dictionary,
	audio: Dictionary,
	fallback_tts: Dictionary
) -> int:
	var purpose: String = source["purpose"]
	var uuid: String = source["uuid"]
	var resolved: String = source["path"]
	var row_epoch := str(row.get("epoch", ""))
	if row_epoch != epoch:
		if purpose == "assistant_tts":
			_remember_fallback(fallback_tts, uuid, row, resolved)
		return 0
	if not FileAccess.file_exists(resolved):
		return 1 if purpose == "image" else 0
	if purpose == "image":
		images[uuid.to_lower()] = resolved
		return 0
	if purpose == "assistant_tts" or not audio.has(uuid.to_lower()):
		audio[uuid.to_lower()] = resolved
	return 0


static func _remember_fallback(
	fallback_tts: Dictionary, uuid: String, row: Dictionary, resolved: String
) -> void:
	var previous: Variant = fallback_tts.get(uuid)
	if (
		previous != null
		and float(row.get("last_used", 0.0)) <= float(previous.get("last_used", 0.0))
	):
		return
	fallback_tts[uuid] = {
		"path": resolved,
		"last_used": float(row.get("last_used", 0.0)),
	}


static func _apply_fallback_audio(
	db: Object, fallback_tts: Dictionary, audio: Dictionary
) -> void:
	for uuid in fallback_tts:
		if audio.has(uuid.to_lower()):
			continue
		var fallback: Dictionary = fallback_tts[uuid]
		var fallback_path := str(fallback.get("path", ""))
		if not FileAccess.file_exists(fallback_path):
			continue
		var source := _cache_message_source(db, str(uuid))
		if source.is_empty() or source == "user":
			continue
		audio[uuid.to_lower()] = fallback_path


static func _cache_setting(db: Object, key: String) -> String:
	if not _has_table(db, "settings"):
		return ""
	if not db.query_with_bindings("SELECT value FROM settings WHERE key=?", [key]):
		return ""
	var rows: Array = db.query_result
	if rows.is_empty() or not rows[0] is Dictionary:
		return ""
	return str(rows[0].get("value", ""))


static func _cache_message_source(db: Object, uuid: String) -> String:
	if not _has_table(db, "messages"):
		return ""
	if not db.query_with_bindings("SELECT body FROM messages WHERE uuid=?", [uuid]):
		return ""
	var rows: Array = db.query_result
	if rows.is_empty() or not rows[0] is Dictionary:
		return ""
	var parsed: Variant = JSON.parse_string(str(rows[0].get("body", "")))
	return str(parsed.get("source", "")) if parsed is Dictionary else ""


static func _has_table(db: Object, name: String) -> bool:
	if not db.query_with_bindings(
		"SELECT name FROM sqlite_master WHERE type='table' AND name=?", [name]
	):
		return false
	return not db.query_result.is_empty()


## media.path 必须是 media/ 下的相对路径；简化后仍需落在 <scope>/media 内，
## 且路径分量不能是符号链接 / junction。
static func _safe_media_path(media_root: String, relative: String) -> String:
	var raw := relative.strip_edges().replace("\\", "/")
	if not raw.begins_with(CACHE_MEDIA_RELATIVE + "/"):
		return ""
	var inner := raw.substr(CACHE_MEDIA_RELATIVE.length() + 1)
	if (
		inner.is_empty()
		or inner.begins_with("/")
		or inner.contains(":")
		or inner.begins_with("~")
	):
		return ""
	var parts := inner.split("/", false)
	if parts.is_empty():
		return ""
	for part in parts:
		if part.is_empty() or part == "." or part == "..":
			return ""
	var resolved := media_root.path_join(inner).simplify_path()
	if not _within(resolved, media_root):
		return ""
	if _has_link(media_root, parts):
		return ""
	return resolved


static func _within(path: String, directory: String) -> bool:
	var base := directory.simplify_path().trim_suffix("/")
	var target := path.simplify_path()
	if OS.get_name() == "Windows":
		base = base.to_lower()
		target = target.to_lower()
	return target == base or target.begins_with(base + "/")


static func _has_link(root: String, parts: PackedStringArray) -> bool:
	var access := DirAccess.open(root)
	if access == null:
		return true
	if access.is_link(root):
		return true
	var current := root
	for part in parts:
		current = current.path_join(part)
		if access.is_link(current):
			return true
	return false


static func _scan_images(directory: String) -> Dictionary:
	var index: Dictionary = {}
	var unmatched := 0
	if not DirAccess.dir_exists_absolute(directory):
		return {"index": index, "unmatched": unmatched}
	for name in DirAccess.get_files_at(directory):
		var extension := name.get_extension().to_lower()
		if not extension in IMAGE_EXTENSIONS:
			continue
		var id := name.get_basename()
		if is_uuid(id):
			index[id.to_lower()] = directory.path_join(name)
		else:
			unmatched += 1
	return {"index": index, "unmatched": unmatched}


static func _fingerprint(root: String) -> Dictionary:
	if _config_matches(root):
		return {"ok": true, "code": "OK"}
	var account := _read_json(root.path_join(ACCOUNT_RELATIVE), ACCOUNT_LIMIT)
	if _looks_like_account(account) and DirAccess.dir_exists_absolute(root.path_join("temp")):
		return {"ok": true, "code": "OK"}
	return {"ok": false, "code": "TARGET_INVALID"}


static func _config_matches(root: String) -> bool:
	var config := _read_json(root.path_join(CONFIG_RELATIVE), CONFIG_LIMIT)
	var live2d: Variant = config.get("live2d")
	if not live2d is Dictionary:
		return false
	var model: Variant = live2d.get("model")
	if not model is Dictionary:
		return false
	var model_path := str(model.get("model_path", "")).strip_edges()
	return not model_path.is_empty() and FileAccess.file_exists(root.path_join(model_path))


static func _looks_like_account(data: Dictionary) -> bool:
	for key in ["username", "auto_login", "token_dpapi", "token", "server_url"]:
		if data.has(key):
			return true
	return false


static func _configured_base_url(root: String) -> String:
	var config := _read_json(root.path_join(CONFIG_RELATIVE), CONFIG_LIMIT)
	var section := "debug_config" if bool(config.get("is_debug", false)) else "release_config"
	var entry: Variant = config.get(section)
	return str(entry.get("base_url", "")) if entry is Dictionary else ""


## 与 Python 端一致：只有整串以 $ 开头才替换环境变量。
static func _expand_env(value: String) -> String:
	if not value.begins_with("$"):
		return value
	var name := value.substr(1)
	if name.begins_with("{") and name.ends_with("}"):
		name = name.substr(1, name.length() - 2)
	var resolved := OS.get_environment(name)
	return resolved if not resolved.is_empty() else value


static func _read_json(path: String, limit: int) -> Dictionary:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null or file.get_length() <= 0 or file.get_length() > limit:
		if file != null:
			file.close()
		return {}
	var text := file.get_as_text()
	file.close()
	var parsed: Variant = JSON.parse_string(text)
	return parsed if parsed is Dictionary else {}


static func _rstrip_slash(value: String) -> String:
	var result := value.strip_edges()
	while result.ends_with("/"):
		result = result.left(result.length() - 1)
	return result


## 复制 Python json.dumps(..., ensure_ascii=True) 的字符串转义。
static func _python_quote(value: String) -> String:
	var result := "\""
	for index in value.length():
		var code := value.unicode_at(index)
		match code:
			ASCII_QUOTE:
				result += "\\\""
			ASCII_BACKSLASH:
				result += "\\\\"
			ASCII_BACKSPACE:
				result += "\\b"
			ASCII_FORM_FEED:
				result += "\\f"
			ASCII_LINE_FEED:
				result += "\\n"
			ASCII_CARRIAGE_RETURN:
				result += "\\r"
			ASCII_TAB:
				result += "\\t"
			_:
				if code < ASCII_PRINTABLE_MIN or code > ASCII_PRINTABLE_MAX:
					if code <= UNICODE_BMP_MAX:
						result += "\\u%04x" % code
					else:
						var offset := code - SURROGATE_OFFSET_BASE
						result += "\\u%04x\\u%04x" % [
							HIGH_SURROGATE_BASE + (offset >> SURROGATE_SHIFT),
							LOW_SURROGATE_BASE + (offset & SURROGATE_MASK),
						]
				else:
					result += String.chr(code)
	return result + "\""


static func _remove_tree(path: String) -> void:
	if not DirAccess.dir_exists_absolute(path):
		return
	for folder in DirAccess.get_directories_at(path):
		_remove_tree(path.path_join(folder))
	for file in DirAccess.get_files_at(path):
		DirAccess.remove_absolute(path.path_join(file))
	DirAccess.remove_absolute(path)


static func _result(ok: bool, code: String, extra: Dictionary) -> Dictionary:
	var result := {"ok": ok, "code": code}
	result.merge(extra, true)
	return result
