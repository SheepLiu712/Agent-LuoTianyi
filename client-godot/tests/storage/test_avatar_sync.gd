extends "res://tests/support/test_harness.gd"

const AvatarSync = preload("res://src/session/avatar_sync.gd")
const AvatarStore = preload("res://src/storage/avatar_store.gd")
const Api = preload("res://src/network/avatar_api.gd")
const Scope = preload("res://src/domain/account_scope.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const SESSION := {"server": "https://example.test", "username": "tester", "user_id": "id", "message_token": "test"}


class Server extends "res://src/network/avatar_api.gd":
	var snapshot := {"user": null, "agent": null}
	var revision := 1
	var uploads: Array[String] = []

	func _init() -> void:
		super(3.0, null)

	func fetch_async(_session: Dictionary, known: String = "", _token: String = "") -> Dictionary:
		if known == str(revision):
			return {"ok": true, "not_modified": true}
		return snapshot.merged({"ok": true, "revision": str(revision)})

	func put_image_async(_session: Dictionary, side: String, image: String, _token: String = "") -> Dictionary:
		return _accept(side, image)

	func clear_image_async(_session: Dictionary, side: String, _token: String = "") -> Dictionary:
		return _accept(side, null)

	func _accept(side: String, image: Variant) -> Dictionary:
		uploads.append(side)
		snapshot[side] = image
		revision += 1
		return fetch_async({})


var _server := Server.new()
var _store: AvatarStore
var _sync: AvatarSync
var _folder: String


func _run_all() -> void:
	var directory := _temp_dir("avatar-sync")
	var logger := ClientLog.new(directory.path_join("logs"))
	_folder = directory.path_join(Scope.compute_key(SESSION.server, SESSION.user_id))
	_store = AvatarStore.new(directory, logger)
	_sync = AvatarSync.new(_store, logger, _server)
	root.add_child(_sync)
	_server.snapshot = {"user": _encoded(Color.RED), "agent": _encoded(Color.RED)}
	_sync.start(SESSION)
	await _frames(2)
	await _check_snapshot_failure()
	await _check_failed_edits()
	await _check_pending_restart()
	_sync.stop()
	_sync.free()
	logger.finish()


func _check_snapshot_failure() -> void:
	_server.snapshot = {"user": _encoded(Color.GREEN), "agent": _encoded(Color.BLUE)}
	_server.revision += 1
	_lock("agent.png", true)
	_sync.refresh()
	_lock("agent.png", false)
	_color("user", Color.RED, "partial snapshot rolls back")
	_color("agent", Color.RED, "failed replacement preserves old image")
	_sync.stop()
	_sync.start(SESSION)
	await _frames(2)
	_color("agent", Color.BLUE, "restart fetches missed snapshot")
	_color("user", Color.GREEN, "both sides update together")
	_server.snapshot.user = null
	_server.revision += 1
	_lock("user.png", true)
	_sync.refresh()
	_lock("user.png", false)
	_color("user", Color.GREEN, "failed remote removal keeps avatar")
	_sync.set_foreground(false)
	_sync.set_foreground(true)
	_check(not _sync.has_custom("user") and not _store.has_avatar("user"), "foreground retries missed removal")


func _check_failed_edits() -> void:
	_lock("avatar-state.json", true)
	_check(not _sync.apply_image(_image(Color.RED), "agent").ok, "state failure rejects edit")
	_color("agent", Color.BLUE, "failed edit does not replace avatar")
	_check(not _sync.reset("agent").ok, "state failure rejects reset")
	_color("agent", Color.BLUE, "failed reset restores avatar")
	_check(not _sync.apply_bytes(_image(Color.RED).save_png_to_buffer(), "user").ok, "reject new avatar")
	_check(not _sync.has_custom("user") and not _store.has_avatar("user"), "rejected new image stays absent")
	_lock("avatar-state.json", false)
	_sync.set_foreground(false)
	_sync.set_foreground(true)
	await _frames(2)
	_check(_server.uploads.is_empty(), "no rejected edit reaches another device")


func _check_pending_restart() -> void:
	_sync.set_foreground(false)
	_check(_sync.apply_image(_image(Color.GREEN), "agent").ok, "queue offline edit")
	_lock("avatar-state.json", true)
	_check(not _sync.reset("agent").ok, "cannot replace queued edit with failed reset")
	_color("agent", Color.GREEN, "previous offline edit kept")
	_sync.set_foreground(true)
	_check(_store.has_pending("agent"), "failed acknowledgement leaves durable pending edit")
	_lock("avatar-state.json", false)
	_sync.stop()
	_sync.start(SESSION)
	await _frames(2)
	_check(not _store.has_pending("agent"), "acknowledgement saved on retry")
	var image := Image.new()
	_eq(image.load_png_from_buffer(Api.decode_image(str(_server.snapshot.agent))), OK, "remote avatar readable")
	if not image.is_empty():
		_eq(image.get_pixel(0, 0), Color.GREEN, "other device sees only successful edit")


func _lock(name: String, value: bool) -> void:
	_eq(FileAccess.set_read_only_attribute(_folder.path_join(name), value), OK, "change file access " + name)


func _color(side: String, expected: Color, message: String) -> void:
	for texture: Texture2D in [_sync.get_texture(side), _store.load_texture(side)]:
		_check(texture != null and texture.get_image().get_pixel(0, 0) == expected, message)


func _image(color: Color) -> Image:
	var image := Image.create(32, 32, false, Image.FORMAT_RGB8)
	image.fill(color)
	return image


func _encoded(color: Color) -> String:
	return Api.encode_image(_image(color).save_png_to_buffer())
