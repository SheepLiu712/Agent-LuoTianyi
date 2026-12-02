extends SceneTree
const AvatarStore = preload("res://src/storage/avatar_store.gd")
const Attachment = preload("res://src/media/image_attachment.gd")
const RecordingLogger = preload("res://tests/support/recording_logger.gd")
var failures: Array[String] = []

class FailingStore:
	extends "res://src/storage/avatar_store.gd"
	func _write(_image: Image) -> Error:
		return ERR_FILE_CANT_WRITE

func check(ok: bool, label: String) -> void:
	if not ok:
		failures.append(label)
		print("FAIL: ", label)

func _initialize() -> void:
	run.call_deferred()

func run() -> void:
	var root := "user://avatar-test-%s" % Time.get_ticks_usec()
	var store = AvatarStore.new(root, RecordingLogger.new())
	store.set_scope("https://example.com", "A")
	check(store.path().begins_with(root), "avatar path lives under the data root")
	check(store.load_texture() == null, "missing avatar reads as no texture")
	check(not store.has_avatar(), "missing avatar reports no custom image")
	_check_save(store)
	_check_isolation(store)
	_check_rejections(store)
	_check_write_failure()
	_check_duplex(store)
	_check_atomic_writes(store)
	_check_state(root)
	_check_pending(root)
	_check_legacy_migration(root)
	_check_cross_server_migration(root)
	_check_cross_server_credentials(root)
	check(store.has_avatar("user") and store.has_avatar("agent"), "both sides survive other checks")
	check(store.clear_side("agent") == OK and not store.has_avatar("agent"), "agent side clears independently")
	check(store.has_avatar("user"), "clearing agent leaves the user avatar alone")
	check(store.clear_side("user") == OK and store.load_texture() == null, "clear removes the avatar")
	_remove(root)
	print("Avatar store: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)

func _check_save(store: RefCounted) -> void:
	var saved: Dictionary = store.save_side("user", _png(512, 256))
	check(saved.ok and saved.texture != null, "valid image is accepted")
	if saved.texture != null:
		check(saved.texture.get_width() == 256 and saved.texture.get_height() == 256, "stored avatar is squared to 256")
	check(store.has_avatar(), "saved avatar reports a custom image")
	check(not FileAccess.file_exists(store.path() + ".tmp"), "no temporary file is left behind")
	var reloaded: Texture2D = store.load_texture()
	check(reloaded != null and reloaded.get_width() == 256, "avatar reads back at 256px")

func _check_isolation(store: RefCounted) -> void:
	store.set_scope("https://example.com", "B")
	check(store.load_texture() == null, "another account starts without an avatar")
	store.set_scope("https://example.com", "A")
	check(store.load_texture() != null, "the first account keeps its own avatar")

func _check_rejections(store: RefCounted) -> void:
	var bmp := Image.create(64, 64, false, Image.FORMAT_RGBA8)
	bmp.fill(Color(1, 1, 1, 1))
	var bmp_bytes := bmp.save_png_to_buffer()
	bmp_bytes[0] = 0x42
	bmp_bytes[1] = 0x4d
	var rejected: Dictionary = store.save_side("user", bmp_bytes)
	check(not rejected.ok and rejected.code == "IMAGE_FORMAT" and not rejected.detail.is_empty(),
		"bitmap uploads are refused with detail")
	var oversized := PackedByteArray()
	oversized.resize(Attachment.MAX_BYTES + 1)
	check(store.save_side("user", oversized).code == "IMAGE_TOO_LARGE", "oversized uploads are refused")
	check(store.save_side("user", PackedByteArray()).code == "IMAGE_FORMAT", "empty uploads are refused")
	check(store.load_texture() != null, "rejected uploads leave the previous avatar intact")

func _check_write_failure() -> void:
	var store = FailingStore.new("user://avatar", RecordingLogger.new())
	store.set_scope("https://example.com", "A")
	var result: Dictionary = store.save_side("user", _png(64, 64))
	check(not result.ok and result.code == "AVATAR_WRITE_FAILED" and not result.detail.is_empty(),
		"write failure keeps the OS error detail")

func _check_duplex(store: RefCounted) -> void:
	var user: Dictionary = store.save_side("user", _png(300, 180, Color(1, 0, 0, 1)))
	var agent: Dictionary = store.save_side("agent", _png(180, 300, Color(0, 0, 1, 1)))
	check(user.ok and user.texture.get_width() == 256, "user side is squared to 256")
	check(agent.ok and agent.texture.get_width() == 256, "agent side is squared to 256")
	check(int(user.get("bytes", PackedByteArray()).size()) > 0, "saved user side returns PNG bytes for upload")
	check(store.path("user") != store.path("agent"), "the two sides use distinct files")
	check(store.has_avatar("user") and store.has_avatar("agent"), "both sides report an image")

func _check_atomic_writes(store: RefCounted) -> void:
	store.save_side("agent", _png(64, 64))
	store.set_revision("atomic-revision")
	check(not FileAccess.file_exists(store.path("user") + ".tmp"), "user image leaves no temp file")
	check(not FileAccess.file_exists(store.path("agent") + ".tmp"), "agent image leaves no temp file")
	check(not FileAccess.file_exists(store.state_path() + ".tmp"), "state JSON leaves no temp file")
	check(not FileAccess.file_exists(store.account_path() + ".tmp"), "account JSON leaves no temp file")

func _check_state(root: String) -> void:
	var store = AvatarStore.new(root, RecordingLogger.new())
	store.set_scope("https://example.com", "A")
	store.set_revision("rev-7")
	store.set_sync_token("token-7")
	var reloaded = AvatarStore.new(root, RecordingLogger.new())
	reloaded.set_scope("https://example.com", "A")
	check(reloaded.get_revision() == "rev-7", "revision persists with the account scope")
	check(reloaded.get_sync_token() == "token-7", "sync token persists with the account scope")
	reloaded.clear_sync_token()
	var cleared = AvatarStore.new(root, RecordingLogger.new())
	cleared.set_scope("https://example.com", "A")
	check(cleared.get_sync_token().is_empty(), "sync token can be cleared")
	check(cleared.get_revision() == "rev-7", "clearing token keeps the revision")

func _check_pending(root: String) -> void:
	var wire := "data:image/png;base64," + Marshalls.raw_to_base64(_png(64, 64))
	var store = AvatarStore.new(root, RecordingLogger.new())
	store.set_scope("https://example.com", "A")
	store.write_pending("user", wire, 123456)
	store.write_pending("agent", null, 654321)
	var reloaded = AvatarStore.new(root, RecordingLogger.new())
	reloaded.set_scope("https://example.com", "A")
	check(reloaded.has_pending("user") and reloaded.has_pending("agent"), "pending sides persist")
	check(str(reloaded.pending_image("user")) == wire, "pending image text persists")
	check(reloaded.pending_updated_at("user") == 123456, "pending update time persists")
	check(reloaded.pending_image("agent") == null and reloaded.has_pending("agent"),
		"an explicit null pending is distinct from no pending")
	check(reloaded.pending_updated_at("agent") == 654321, "null pending keeps its update time")
	reloaded.clear_pending("user")
	var cleared = AvatarStore.new(root, RecordingLogger.new())
	cleared.set_scope("https://example.com", "A")
	check(not cleared.has_pending("user") and cleared.has_pending("agent"), "single pending side can be cleared")
	cleared.clear_pending_all()
	var empty = AvatarStore.new(root, RecordingLogger.new())
	empty.set_scope("https://example.com", "A")
	check(empty.pending_sides().is_empty(), "all pending can be cleared")

func _check_legacy_migration(root: String) -> void:
	var server := "https://legacy.example"
	var seed = AvatarStore.new(root, RecordingLogger.new())
	seed.set_scope(server, "L")
	var legacy: String = seed.path("user").get_base_dir().path_join("avatar.png")
	_write(legacy, _png(256, 256, Color(0, 1, 0, 1)))
	check(not seed.has_avatar("user"), "legacy fixture starts without user.png")
	var migrated = AvatarStore.new(root, RecordingLogger.new())
	migrated.set_scope(server, "L")
	check(migrated.has_avatar("user"), "legacy avatar.png becomes the user side")
	check(not FileAccess.file_exists(legacy), "legacy avatar.png is moved, not duplicated")
	check(migrated.load_texture("user") != null, "migrated user avatar reads back")
	check(not migrated.has_avatar("agent"), "legacy migration does not invent an agent side")
	var moved = AvatarStore.new(root, RecordingLogger.new())
	moved.set_scope("https://other.example", "L")
	check(moved.has_pending("user"), "legacy user avatar is known across servers")


func _check_cross_server_migration(root: String) -> void:
	var first := "https://a.example"
	var second := "https://b.example"
	var store = AvatarStore.new(root, RecordingLogger.new())
	store.set_scope(first, "M")
	var saved: Dictionary = store.save_side("user", _png(64, 64, Color(1, 0, 0, 1)))
	var expected := "data:image/png;base64," + Marshalls.raw_to_base64(saved.get("bytes", PackedByteArray()))
	store.set_revision("rev-a")
	store.set_sync_token("token-a")
	store.set_scope(second, "M")
	check(store.pending_sides() == ["user"], "saved user side becomes pending on the new server")
	check(str(store.pending_image("user")) == expected, "migrated pending carries the known image")
	check(store.get_revision().is_empty(), "server switch clears the target revision")
	check(store.get_sync_token().is_empty(), "server switch does not borrow the first server token")
	check(store.load_texture("user") == null, "migration does not fabricate a local image for the new server")
	store.set_revision("rev-b")
	store.set_sync_token("token-b")
	store.clear_pending("user")
	store.set_scope(first, "M")
	check(store.has_pending("user"), "returning to the first server repends the known side")
	check(store.get_revision().is_empty(), "returning also clears the first server revision")
	check(store.get_sync_token() == "token-a", "the first server keeps its own sync token")

	var null_store = AvatarStore.new(root, RecordingLogger.new())
	null_store.set_scope(first, "N")
	null_store.save_side("agent", _png(64, 64, Color(0, 0, 1, 1)))
	null_store.clear_side("agent")
	check(not null_store.has_avatar("agent"), "cleared agent side removes its local file")
	null_store.set_scope(second, "N")
	check(null_store.has_pending("agent"), "a synced null side is known across servers")
	check(null_store.pending_image("agent") == null, "migrated null pending stays explicit null")
	check(null_store.read_pending("agent").has("image"), "migrated null is a pending entry, not an empty one")
	null_store.clear_pending("agent")
	null_store.set_scope(first, "N")
	check(null_store.has_pending("agent") and null_store.pending_image("agent") == null,
		"a known null repends when returning to the first server")


func _check_cross_server_credentials(root: String) -> void:
	var first := "https://a.example"
	var second := "https://b.example"
	var store = AvatarStore.new(root, RecordingLogger.new())
	store.set_scope(first, "C")
	store.set_revision("rev-a")
	store.set_sync_token("token-a")
	store.set_scope(second, "C")
	check(store.get_revision().is_empty() and store.get_sync_token().is_empty(),
		"the second server starts without first server credentials")
	store.set_revision("rev-b")
	store.set_sync_token("token-b")
	store.set_scope(first, "C")
	check(store.get_revision().is_empty(), "switching back clears the first server revision")
	check(store.get_sync_token() == "token-a", "switching back restores the first server token")
	store.set_scope(second, "C")
	check(store.get_revision().is_empty(), "the second server revision is cleared on return")
	check(store.get_sync_token() == "token-b", "the second server token is isolated and restored")

func _png(width: int, height: int, color: Color = Color(0.4, 0.8, 1, 1)) -> PackedByteArray:
	var image := Image.create(width, height, false, Image.FORMAT_RGBA8)
	image.fill(color)
	return image.save_png_to_buffer()

func _write(path: String, bytes: PackedByteArray) -> void:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(path.get_base_dir()))
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		return
	file.store_buffer(bytes)
	file.close()

func _remove(path: String) -> void:
	var directory := ProjectSettings.globalize_path(path)
	if not DirAccess.dir_exists_absolute(directory):
		return
	for folder in DirAccess.get_directories_at(directory):
		_remove_absolute(directory.path_join(folder))
	for file in DirAccess.get_files_at(directory):
		DirAccess.remove_absolute(directory.path_join(file))
	DirAccess.remove_absolute(directory)

func _remove_absolute(directory: String) -> void:
	for folder in DirAccess.get_directories_at(directory):
		_remove_absolute(directory.path_join(folder))
	for file in DirAccess.get_files_at(directory):
		DirAccess.remove_absolute(directory.path_join(file))
	DirAccess.remove_absolute(directory)
