extends RefCounted
## 每个账号作用域保存双方头像、同步凭据与离线待办。
## 图片是普通 PNG 文件，revision/token/pending 放同一目录的 JSON，写入都走临时文件。

const Attachment = preload("res://src/media/image_attachment.gd")
const AvatarImageFraming = preload("res://src/media/avatar_image_framing.gd")
const AccountScope = preload("res://src/domain/account_scope.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const ClientLog = preload("res://src/logging/client_log.gd")

const ALLOWED_MIME: Array[String] = [
	"image/png", "image/jpeg", "image/webp",
]
const SIDES: Array[String] = ["user", "agent"]
const USER_FILE := "user.png"
const AGENT_FILE := "agent.png"
## 旧版本只存一张 avatar.png；读到时迁移成 user 侧，避免用户重新选图。
const LEGACY_FILE := "avatar.png"
const STATE_FILE := "avatar-state.json"
## 跨服务器的已知头像按 username 存一份；换服时据此重建目标服 pending。
const ACCOUNT_DIR := "accounts"
const PNG_PREFIX := "data:image/png;base64,"
const FULL_FRAME_ZOOM := 1.0

var _root := ""
var _directory := ""
var _server := ""
var _username := ""
var _account_file := ""
var _account: Dictionary = {}
var _logger: ClientLog
var _state: Dictionary = {}


func _init(root: String, logger: ClientLog) -> void:
	_root = root
	_logger = logger


func set_scope(server: String, username: String) -> void:
	_server = ServerAddress.normalize(server)
	_username = username
	var scope := AccountScope.compute_key(server, username)
	_directory = _root.path_join(scope) if not scope.is_empty() else ""
	_state = {}
	_account_file = ""
	_account = _default_account()
	if _directory.is_empty():
		return
	_account_file = _account_file_path()
	_account = _read_account()
	_migrate_legacy()
	_state = _read_state()
	_remember_scope_state()
	if str(_account.get("last_server", "")) != _server:
		_migrate_known_images()


func has_avatar(side: String = "user") -> bool:
	var target := _side_path(side)
	return not target.is_empty() and FileAccess.file_exists(target)


func load_texture(side: String = "user") -> Texture2D:
	if not has_avatar(side):
		return null
	var image := Image.load_from_file(
		ProjectSettings.globalize_path(_side_path(side))
	)
	if image == null:
		return null
	return ImageTexture.create_from_image(image)


## 选图对话框只给路径，读盘留在这里，界面层因此不必碰文件系统。
func read_bytes(path: String) -> PackedByteArray:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return PackedByteArray()
	var bytes := file.get_buffer(file.get_length())
	file.close()
	return bytes


func read_image(path: String) -> Image:
	var image := Image.load_from_file(path)
	return image if image != null and not image.is_empty() else null


func save_image_side(side: String, image: Image) -> Dictionary:
	if side not in SIDES:
		return _failure("INVALID_INPUT", "unknown avatar side")
	if _directory.is_empty():
		return _failure("NO_ACCOUNT", "no active account scope")
	var squared := AvatarImageFraming.crop(
		image, Vector2.ZERO, FULL_FRAME_ZOOM
	)
	if squared == null:
		return _failure("IMAGE_FORMAT", "image is unavailable")
	var written := _write_side(side, squared)
	if written != OK:
		return _failure("AVATAR_WRITE_FAILED", error_string(written))
	var png := squared.save_png_to_buffer()
	_remember_png(side, png)
	return {
		"ok": true,
		"code": "OK",
		"texture": ImageTexture.create_from_image(squared),
		"bytes": png,
	}


func save_side(side: String, bytes: PackedByteArray) -> Dictionary:
	if side not in SIDES:
		return _failure("INVALID_INPUT", "unknown avatar side")
	if _directory.is_empty():
		return _failure("NO_ACCOUNT", "no active account scope")
	if bytes.size() > Attachment.MAX_BYTES:
		return _failure(
			"IMAGE_TOO_LARGE",
			"image exceeds %d bytes" % Attachment.MAX_BYTES,
		)
	# 先按魔数过滤格式，再解码：不支持的格式根本不该走进解码器。
	if Attachment.detect_mime(bytes) not in ALLOWED_MIME:
		return _failure("IMAGE_FORMAT", "unsupported image format")
	var attachment := Attachment.decode_bytes(bytes, "")
	if not bool(attachment.get("ok", false)):
		return _failure(
			str(attachment.get("code", "INVALID_IMAGE")),
			str(attachment.get("detail", "image validation failed")),
		)
	var texture: Texture2D = attachment.get("texture")
	if texture == null:
		return _failure("IMAGE_FORMAT", "decoded image is unavailable")
	var source: Image = texture.get_image()
	if source == null:
		return _failure("IMAGE_FORMAT", "decoded image is unavailable")
	var squared := AvatarImageFraming.fit_square(source)
	var written := _write_side(side, squared)
	if written != OK:
		return _failure("AVATAR_WRITE_FAILED", error_string(written))
	var png := squared.save_png_to_buffer()
	_remember_png(side, png)
	return {
		"ok": true,
		"code": "OK",
		"texture": ImageTexture.create_from_image(squared),
		"bytes": png,
	}


func clear_side(side: String) -> Error:
	if side not in SIDES:
		return OK
	if not has_avatar(side):
		_remember_side(side, null)
		return OK
	var error := DirAccess.remove_absolute(
		ProjectSettings.globalize_path(_side_path(side))
	)
	if error == OK:
		_remember_side(side, null)
	elif _logger != null:
		_logger.record_as("storage", "storage_avatar_clear_failed", {
			"scope": "file",
			"operation": "avatar_clear",
			"outcome": "failure",
			"duration_ms": 0,
			"code": "AVATAR_WRITE_FAILED",
			"detail": error_string(error),
			"phase": "error",
			"level": "ERROR",
		})
	return error


func get_revision() -> String:
	return str(_state.get("revision", ""))


func set_revision(value: String) -> Error:
	if get_revision() == value:
		return OK
	_state["revision"] = value
	return _persist_state()


func get_sync_token() -> String:
	return str(_state.get("sync_token", ""))


func set_sync_token(value: String) -> Error:
	if value.is_empty():
		return clear_sync_token()
	if get_sync_token() == value:
		return OK
	_state["sync_token"] = value
	return _persist_state()


func clear_sync_token() -> Error:
	if not _state.has("sync_token"):
		return OK
	_state.erase("sync_token")
	return _persist_state()


func has_pending(side: String) -> bool:
	var pending: Dictionary = _state.get("pending", {})
	return pending.has(side)


func first_pending_side() -> String:
	var sides := _pending_sides()
	return str(sides[0]) if not sides.is_empty() else ""


## 返回 String 或 null；调用方先用 has_pending 区分「没有待办」与「待上传 null」。
func pending_image(side: String) -> Variant:
	var entry := _read_pending(side)
	return entry.get("image") if entry.has("image") else null


func write_pending(
	side: String, image_base64: Variant, updated_at: int
) -> Error:
	if side not in SIDES:
		return ERR_INVALID_PARAMETER
	if image_base64 != null and not image_base64 is String:
		return ERR_INVALID_PARAMETER
	var pending: Dictionary = _state.get("pending", {})
	pending[side] = {"image": image_base64, "updated_at": updated_at}
	_state["pending"] = pending
	return _persist_state()


func clear_pending(side: String) -> Error:
	var pending: Dictionary = _state.get("pending", {})
	if not pending.has(side):
		return OK
	pending.erase(side)
	_state["pending"] = pending
	return _persist_state()


func _pending_sides() -> Array[String]:
	var result: Array[String] = []
	var pending: Dictionary = _state.get("pending", {})
	for side in SIDES:
		if pending.has(side):
			result.append(side)
	return result


func _read_pending(side: String) -> Dictionary:
	var pending: Dictionary = _state.get("pending", {})
	if not pending.has(side) or not pending[side] is Dictionary:
		return {}
	return (pending[side] as Dictionary).duplicate(true)


# 旧作用域里的图片或待上传项都是「已知头像」；共享记录缺失时据此补种。
func _remember_scope_state() -> void:
	var images: Dictionary = _account.get("images", {})
	var pending: Dictionary = _state.get("pending", {})
	var has_changed := false
	for side in SIDES:
		var entry: Variant = pending.get(side)
		if entry is Dictionary and entry.has("image"):
			if not images.has(side) or images[side] != entry.get("image"):
				images[side] = entry.get("image")
				has_changed = true
			continue
		if images.has(side) or not has_avatar(side):
			continue
		var bytes := read_bytes(_side_path(side))
		if bytes.is_empty():
			continue
		images[side] = PNG_PREFIX + Marshalls.raw_to_base64(bytes)
		has_changed = true
	if has_changed:
		_account["images"] = images
		_persist_account()


# 每次换服（包括 A→B→A）都把已知两侧搬进目标服 pending，并让 revision 归零。
# 未知的一侧仍留给远端快照补全。
func _migrate_known_images() -> void:
	var images: Dictionary = _account.get("images", {})
	var pending: Dictionary = {}
	var now := Time.get_ticks_msec()
	for side in SIDES:
		if images.has(side):
			pending[side] = {"image": images[side], "updated_at": now}
	_state["pending"] = pending
	_state["revision"] = ""
	_account["last_server"] = _server
	_persist_state()
	_persist_account()


func _remember_png(side: String, bytes: PackedByteArray) -> void:
	if bytes.is_empty():
		return
	_remember_side(side, PNG_PREFIX + Marshalls.raw_to_base64(bytes))


func _remember_side(side: String, image: Variant) -> void:
	if _account_file.is_empty():
		return
	if image != null and not image is String:
		return
	var images: Dictionary = _account.get("images", {})
	if images.has(side) and images[side] == image:
		return
	images[side] = image
	_account["images"] = images
	_persist_account()


func _default_state() -> Dictionary:
	return {"revision": "", "sync_token": "", "pending": {}}


func _default_account() -> Dictionary:
	return {"images": {}, "last_server": ""}


func _read_account() -> Dictionary:
	var result := _default_account()
	var data := _read_json(_account_file)
	if data.is_empty():
		return result
	var images: Dictionary = {}
	var stored_images: Variant = data.get("images")
	if stored_images is Dictionary:
		for side in SIDES:
			if not stored_images.has(side):
				continue
			var image: Variant = stored_images.get(side)
			if image != null and not image is String:
				continue
			images[side] = image
	result["images"] = images
	var last_server: Variant = data.get("last_server")
	if last_server is String:
		result["last_server"] = str(last_server)
	return result


func _read_state() -> Dictionary:
	var result := _default_state()
	var data := _read_json(_state_path())
	if data.is_empty():
		return result
	var revision: Variant = data.get("revision")
	if revision is String:
		result["revision"] = str(revision)
	var sync_token: Variant = data.get("sync_token")
	if sync_token is String:
		result["sync_token"] = str(sync_token)
	var pending: Dictionary = {}
	var stored_pending: Variant = data.get("pending")
	if stored_pending is Dictionary:
		for side in SIDES:
			var entry: Variant = stored_pending.get(side)
			if not entry is Dictionary or not entry.has("image"):
				continue
			var image: Variant = entry.get("image")
			if image != null and not image is String:
				continue
			pending[side] = {
				"image": image,
				"updated_at": int(entry.get("updated_at", 0)),
			}
	result["pending"] = pending
	return result


func _read_json(target: String) -> Dictionary:
	if target.is_empty() or not FileAccess.file_exists(target):
		return {}
	var file := FileAccess.open(target, FileAccess.READ)
	if file == null:
		return {}
	var text := file.get_as_text()
	file.close()
	var parser := JSON.new()
	if parser.parse(text) != OK or not parser.data is Dictionary:
		return {}
	return parser.data


func _persist_state() -> Error:
	return _write_json(_state_path(), _state, "avatar_state")


func _persist_account() -> Error:
	return _write_json(_account_file, _account, "avatar_account")


func _write_json(
	target: String, data: Dictionary, operation: String
) -> Error:
	if target.is_empty():
		return ERR_UNCONFIGURED
	var global_target := ProjectSettings.globalize_path(target)
	var directory := global_target.get_base_dir()
	var made := DirAccess.make_dir_recursive_absolute(directory)
	if made != OK and not DirAccess.dir_exists_absolute(directory):
		_log_state_failure(error_string(made), operation, target)
		return made
	var temporary := global_target + ".tmp"
	var file := FileAccess.open(temporary, FileAccess.WRITE)
	if file == null:
		_log_state_failure("cannot open avatar state file", operation, target)
		return FileAccess.get_open_error()
	file.store_string(JSON.stringify(data))
	file.flush()
	var error := file.get_error()
	file.close()
	if error != OK:
		DirAccess.remove_absolute(temporary)
		_log_state_failure(error_string(error), operation, target)
		return error
	if DirAccess.rename_absolute(temporary, global_target) != OK:
		DirAccess.remove_absolute(temporary)
		_log_state_failure("cannot replace avatar state file", operation, target)
		return ERR_FILE_CANT_WRITE
	return OK


func _log_state_failure(
	detail: String, operation: String, target: String = ""
) -> void:
	if _logger == null:
		return
	_logger.record_as("storage", "storage_avatar_save_failed", {
		"scope": "file",
		"operation": operation,
		"target": target,
		"outcome": "failure",
		"duration_ms": 0,
		"code": "AVATAR_WRITE_FAILED",
		"detail": detail,
		"phase": "error",
		"level": "ERROR",
	})


# 旧版本的单图直接改名为 user.png；改名失败才走复制，避免迁移本身丢图。
func _migrate_legacy() -> void:
	var legacy := _directory.path_join(LEGACY_FILE)
	var user := _directory.path_join(USER_FILE)
	if not FileAccess.file_exists(legacy) or FileAccess.file_exists(user):
		return
	var global_legacy := ProjectSettings.globalize_path(legacy)
	var global_user := ProjectSettings.globalize_path(user)
	var directory := global_user.get_base_dir()
	var made := DirAccess.make_dir_recursive_absolute(directory)
	if made != OK and not DirAccess.dir_exists_absolute(directory):
		return
	if DirAccess.rename_absolute(global_legacy, global_user) == OK:
		return
	var bytes := read_bytes(legacy)
	if bytes.is_empty():
		return
	var temporary := global_user + ".tmp"
	var file := FileAccess.open(temporary, FileAccess.WRITE)
	if file == null:
		return
	file.store_buffer(bytes)
	file.close()
	if DirAccess.rename_absolute(temporary, global_user) == OK:
		DirAccess.remove_absolute(global_legacy)
	else:
		DirAccess.remove_absolute(temporary)


func _side_path(side: String) -> String:
	if _directory.is_empty():
		return ""
	return _directory.path_join(AGENT_FILE if side == "agent" else USER_FILE)


func _state_path() -> String:
	return "" if _directory.is_empty() else _directory.path_join(STATE_FILE)


func _account_file_path() -> String:
	if _username.is_empty():
		return ""
	return _root.path_join(ACCOUNT_DIR).path_join(
		_username.sha256_text() + ".json"
	)


func _write_side(side: String, image: Image) -> Error:
	return _write_to(image, _side_path(side))


# 先写临时文件再整体改名：中途失败不会留下半张头像。
func _write_to(image: Image, target_path: String) -> Error:
	if target_path.is_empty():
		return ERR_UNAUTHORIZED
	var target := ProjectSettings.globalize_path(target_path)
	var directory := target.get_base_dir()
	var made := DirAccess.make_dir_recursive_absolute(directory)
	if made != OK and not DirAccess.dir_exists_absolute(directory):
		return made
	var temporary := target + ".tmp"
	var error := image.save_png(temporary)
	if error != OK:
		return error
	if DirAccess.rename_absolute(temporary, target) != OK:
		DirAccess.remove_absolute(temporary)
		return ERR_FILE_CANT_WRITE
	return OK


func _failure(code: String, detail: String = "") -> Dictionary:
	if _logger != null:
		_logger.record_as("storage", "storage_avatar_save_failed", {
			"scope": "file",
			"operation": "avatar_save",
			"outcome": "failure",
			"duration_ms": 0,
			"code": code,
			"detail": detail,
			"phase": "error",
			"level": "ERROR",
		})
	return {"ok": false, "code": code, "detail": detail, "texture": null}
