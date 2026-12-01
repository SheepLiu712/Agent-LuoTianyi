extends RefCounted
## 每个账号作用域保存双方头像、同步凭据与离线待办。
## 图片仍是普通 PNG 文件，revision/token/pending 放同一目录的 JSON，写入都走临时文件。
const Attachment = preload("res://src/media/image_attachment.gd")
const AvatarImage = preload("res://src/media/avatar_image.gd")
const AccountScope = preload("res://src/domain/account_scope.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const ALLOWED_MIME := ["image/png", "image/jpeg", "image/webp"]
const SIDES := ["user", "agent"]
const USER_FILE := "user.png"
const AGENT_FILE := "agent.png"
## 旧版本只存一张 avatar.png；读到时迁移成 user 侧，避免用户重新选图。
const LEGACY_FILE := "avatar.png"
const STATE_FILE := "avatar-state.json"
## 跨服务器的已知头像按 username 存一份；换服时据此重建目标服 pending。
const ACCOUNT_DIR := "accounts"
const PNG_PREFIX := "data:image/png;base64,"
var _root := ""
var _directory := ""
var _server := ""
var _username := ""
var _account_path := ""
var _account: Dictionary = {}
var _logger: RefCounted
var _state: Dictionary = {}

func _init(root: String = "user://avatar", logger: RefCounted = null) -> void:
	_root = root
	_logger = logger

func set_scope(server: String, username: String) -> void:
	_server = ServerAddress.normalize(server)
	_username = username
	var scope := AccountScope.key(server, username)
	_directory = _root.path_join(scope) if not scope.is_empty() else ""
	_state = {}
	_account_path = ""
	_account = _default_account()
	if _directory.is_empty():
		return
	_account_path = account_path()
	_account = _read_account()
	_migrate_legacy()
	_state = _read_state()
	_remember_scope_state()
	if str(_account.get("last_server", "")) != _server:
		_migrate_known_images()


## Python 侧把这一步叫 activate；Godot 沿用 set_scope，这里保留同名入口。
func activate(server: String, username: String) -> void:
	set_scope(server, username)


func path(side: String = "user") -> String:
	if _directory.is_empty():
		return ""
	return _directory.path_join(AGENT_FILE if side == "agent" else USER_FILE)

func state_path() -> String:
	return "" if _directory.is_empty() else _directory.path_join(STATE_FILE)


## 已知头像（含显式 null）与最后一次激活的服务器，供换服迁移使用。
func account_path() -> String:
	if _username.is_empty():
		return ""
	return _root.path_join(ACCOUNT_DIR).path_join(_username.sha256_text() + ".json")


func has_avatar(side: String = "user") -> bool:
	var target := path(side)
	return not target.is_empty() and FileAccess.file_exists(target)

func load_texture(side: String = "user") -> Texture2D:
	if not has_avatar(side):
		return null
	var image := Image.load_from_file(ProjectSettings.globalize_path(path(side)))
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


func save_image(image: Image) -> Dictionary:
	return save_image_side("user", image)


func save_image_side(side: String, image: Image) -> Dictionary:
	if side not in SIDES:
		return _result("INVALID_INPUT", "unknown avatar side")
	if _directory.is_empty():
		return _result("NO_ACCOUNT", "no active account scope")
	var squared := AvatarImage.crop(image, Vector2.ZERO, 1.0)
	if squared == null:
		return _result("IMAGE_FORMAT", "image is unavailable")
	var written := _write_side(side, squared)
	if written != OK:
		return _result("AVATAR_WRITE_FAILED", error_string(written))
	var png := squared.save_png_to_buffer()
	_remember_png(side, png)
	return {"ok": true, "code": "OK", "texture": ImageTexture.create_from_image(squared),
		"bytes": png}


func save(bytes: PackedByteArray) -> Dictionary:
	return save_side("user", bytes)


func save_side(side: String, bytes: PackedByteArray) -> Dictionary:
	if side not in SIDES:
		return _result("INVALID_INPUT", "unknown avatar side")
	if _directory.is_empty():
		return _result("NO_ACCOUNT", "no active account scope")
	if bytes.size() > Attachment.MAX_BYTES:
		return _result("IMAGE_TOO_LARGE", "image exceeds %d bytes" % Attachment.MAX_BYTES)
	# 先按魔数过滤格式，再解码：不支持的格式根本不该走进解码器。
	if Attachment.detect_mime(bytes) not in ALLOWED_MIME:
		return _result("IMAGE_FORMAT", "unsupported image format")
	var attachment := Attachment.from_bytes(bytes, "")
	if not attachment.ok:
		return _result(str(attachment.code), str(attachment.get("detail", "image validation failed")))
	var source: Image = attachment.texture.get_image()
	if source == null:
		return _result("IMAGE_FORMAT", "decoded image is unavailable")
	var squared := AvatarImage.fit_square(source)
	var written := _write_side(side, squared)
	if written != OK:
		return _result("AVATAR_WRITE_FAILED", error_string(written))
	var png := squared.save_png_to_buffer()
	_remember_png(side, png)
	return {"ok": true, "code": "OK", "texture": ImageTexture.create_from_image(squared),
		"bytes": png}

func clear() -> Error:
	return clear_side("user")


func clear_side(side: String) -> Error:
	if side not in SIDES:
		return OK
	if not has_avatar(side):
		_remember_side(side, null)
		return OK
	var error := DirAccess.remove_absolute(ProjectSettings.globalize_path(path(side)))
	if error == OK:
		_remember_side(side, null)
	if error != OK and _logger != null:
		_logger.record_as("storage", "storage_avatar_clear_failed", {"scope":"file", "operation":"avatar_clear",
			"outcome":"failure", "duration_ms":0, "code":"AVATAR_WRITE_FAILED",
			"detail":error_string(error), "phase":"error", "level":"ERROR"})
	return error

## 先写临时文件再整体改名：中途失败不会留下半张头像。
func _write(image: Image) -> Error:
	return _write_to(image, path("user"))


func _write_side(side: String, image: Image) -> Error:
	return _write(image) if side == "user" else _write_to(image, path(side))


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

func get_revision() -> String:
	return str(_state.get("revision", ""))


func set_revision(value: String) -> void:
	if get_revision() == value:
		return
	_state["revision"] = value
	_persist_state()


func get_sync_token() -> String:
	return str(_state.get("sync_token", ""))


func set_sync_token(value: String) -> void:
	if value.is_empty():
		clear_sync_token()
		return
	if get_sync_token() == value:
		return
	_state["sync_token"] = value
	_persist_state()


func clear_sync_token() -> void:
	if not _state.has("sync_token"):
		return
	_state.erase("sync_token")
	_persist_state()


func has_pending(side: String) -> bool:
	var pending: Dictionary = _state.get("pending", {})
	return pending.has(side)


func pending_sides() -> Array[String]:
	var result: Array[String] = []
	var pending: Dictionary = _state.get("pending", {})
	for side in SIDES:
		if pending.has(side):
			result.append(side)
	return result


func first_pending_side() -> String:
	var sides := pending_sides()
	return str(sides[0]) if not sides.is_empty() else ""


func read_pending(side: String) -> Dictionary:
	var pending: Dictionary = _state.get("pending", {})
	if not pending.has(side) or not pending[side] is Dictionary:
		return {}
	return (pending[side] as Dictionary).duplicate(true)


## 返回 String 或 null；调用方先用 has_pending 区分「没有待办」与「待上传 null」。
func pending_image(side: String) -> Variant:
	var entry := read_pending(side)
	return entry.get("image") if entry.has("image") else null


func pending_updated_at(side: String) -> int:
	var entry := read_pending(side)
	return int(entry.get("updated_at", 0))


func write_pending(side: String, image_base64: Variant, updated_at: int) -> void:
	if side not in SIDES:
		return
	var pending: Dictionary = _state.get("pending", {})
	pending[side] = {"image": image_base64, "updated_at": updated_at}
	_state["pending"] = pending
	_persist_state()


func clear_pending(side: String) -> void:
	var pending: Dictionary = _state.get("pending", {})
	if not pending.has(side):
		return
	pending.erase(side)
	_state["pending"] = pending
	_persist_state()


func clear_pending_all() -> void:
	if not _state.has("pending") or (_state.pending as Dictionary).is_empty():
		return
	_state["pending"] = {}
	_persist_state()

## 旧作用域里的图片或待上传项都是「已知头像」；共享记录缺失时据此补种。
func _remember_scope_state() -> void:
	var images: Dictionary = _account.get("images", {})
	var pending: Dictionary = _state.get("pending", {})
	var changed := false
	for side in SIDES:
		var entry: Variant = pending.get(side)
		if entry is Dictionary and entry.has("image"):
			if not images.has(side) or images[side] != entry.get("image"):
				images[side] = entry.get("image")
				changed = true
			continue
		if images.has(side) or not has_avatar(side):
			continue
		var bytes := read_bytes(path(side))
		if bytes.is_empty():
			continue
		images[side] = PNG_PREFIX + Marshalls.raw_to_base64(bytes)
		changed = true
	if changed:
		_account["images"] = images
		_persist_account()


## 每次换服（包括 A→B→A）都把已知两侧搬进目标服 pending，并让 revision 归零。
## 未知的一侧仍留给远端快照补全。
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
	if _account_path.is_empty():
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
	var data := _read_json(account_path())
	if data.is_empty():
		return result
	var images: Dictionary = {}
	if data.get("images") is Dictionary:
		for side in SIDES:
			if not data.images.has(side):
				continue
			var image: Variant = data.images.get(side)
			if image != null and not image is String:
				continue
			images[side] = image
	result["images"] = images
	if data.get("last_server") is String:
		result["last_server"] = data.last_server
	return result


func _read_state() -> Dictionary:
	var result := _default_state()
	var data := _read_json(state_path())
	if data.is_empty():
		return result
	if data.get("revision") is String:
		result["revision"] = data.revision
	if data.get("sync_token") is String:
		result["sync_token"] = data.sync_token
	var pending: Dictionary = {}
	if data.get("pending") is Dictionary:
		for side in SIDES:
			var entry: Variant = data.pending.get(side)
			if not entry is Dictionary or not entry.has("image"):
				continue
			var image: Variant = entry.get("image")
			if image != null and not image is String:
				continue
			pending[side] = {"image": image, "updated_at": int(entry.get("updated_at", 0))}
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


func _persist_state() -> void:
	_write_json(state_path(), _state, "avatar_state")


func _persist_account() -> void:
	_write_json(account_path(), _account, "avatar_account")


func _write_json(target: String, data: Dictionary, operation: String) -> void:
	if target.is_empty():
		return
	var global_target := ProjectSettings.globalize_path(target)
	var directory := global_target.get_base_dir()
	var made := DirAccess.make_dir_recursive_absolute(directory)
	if made != OK and not DirAccess.dir_exists_absolute(directory):
		_log_state_failure(error_string(made), operation)
		return
	var temporary := global_target + ".tmp"
	var file := FileAccess.open(temporary, FileAccess.WRITE)
	if file == null:
		_log_state_failure("cannot open avatar state file", operation)
		return
	file.store_string(JSON.stringify(data))
	file.close()
	if DirAccess.rename_absolute(temporary, global_target) != OK:
		DirAccess.remove_absolute(temporary)
		_log_state_failure("cannot replace avatar state file", operation)


func _log_state_failure(detail: String, operation: String = "avatar_state") -> void:
	if _logger == null:
		return
	_logger.record_as("storage", "storage_avatar_save_failed", {"scope":"file", "operation":"avatar_state",
		"target":operation,
		"outcome":"failure", "duration_ms":0, "code":"AVATAR_WRITE_FAILED",
		"detail":detail, "phase":"error", "level":"ERROR"})


## 旧版本的单图直接改名为 user.png；改名失败才走复制，避免迁移本身丢图。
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

func _result(code: String, detail: String = "") -> Dictionary:
	if code != "OK" and _logger != null:
		_logger.record_as("storage", "storage_avatar_save_failed", {"scope":"file", "operation":"avatar_save",
			"outcome":"failure", "duration_ms":0, "code":code, "detail":detail, "phase":"error", "level":"ERROR"})
	return {"ok": false, "code": code, "detail": detail, "texture": null}
