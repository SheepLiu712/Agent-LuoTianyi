extends "res://tests/support/test_harness.gd"

const DraftStore = preload("res://src/storage/draft_store.gd")
const AvatarStore = preload("res://src/storage/avatar_store.gd")
const Database = preload("res://src/storage/local_cache_database.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const AccountScope = preload("res://src/domain/account_scope.gd")
const SERVER: String = "http://127.0.0.1:8000"
const USERNAME: String = "file-store-tester"


func _run_all() -> void:
	var root: String = _temp_dir("storage-stores")
	var logger: ClientLog = ClientLog.new(root.path_join("logs"))
	var scope: String = AccountScope.compute_key(SERVER, USERNAME)
	var image: Image = Image.create(16, 8, false, Image.FORMAT_RGBA8)
	image.fill(Color(0.2, 0.5, 0.8, 1.0))
	var png: PackedByteArray = image.save_png_to_buffer()
	_check_drafts(root.path_join("drafts"), scope, png, logger)
	_check_avatar_credentials(root.path_join("secure"), scope, logger)
	_check_avatars(root.path_join("avatars"), scope, png, logger)
	_check_dynamics(root.path_join("database"), scope)
	image = null
	logger.finish()
	logger = null
	_remove_tree(root)
	_check(not DirAccess.dir_exists_absolute(root), "temporary stores and logs removed")


func _check_drafts(root: String, scope: String, png: PackedByteArray, logger: ClientLog) -> void:
	var store: DraftStore = DraftStore.new(root, logger)
	_eq(store.write_text(scope, "chat", "  preserved draft  "), OK, "save draft text")
	_eq(store.write_attachment(scope, "chat", png, "image/png"), OK, "save draft attachment")
	var document: String = root.path_join(scope.sha256_text() + ".json")
	var attachment: String = root.path_join(scope.sha256_text()).path_join("chat".sha256_text() + ".image")
	_check(FileAccess.file_exists(document), "draft document persisted")
	_check(FileAccess.file_exists(attachment), "draft attachment persisted")
	store = DraftStore.new(root, logger)
	_eq(store.read_text(scope, "chat"), "  preserved draft  ", "new store reads saved draft")
	var loaded: Dictionary = store.read_attachment(scope, "chat")
	_eq(loaded.get("ok", false), true, "read attachment succeeds")
	_eq(loaded.get("bytes", PackedByteArray()), png, "attachment bytes restored")
	_eq(loaded.get("mime", ""), "image/png", "attachment MIME restored")
	_eq(store.clear_text(scope, "chat"), OK, "delete draft text")
	_eq(store.clear_attachment(scope, "chat"), OK, "delete attachment")
	store = DraftStore.new(root, logger)
	_eq(store.read_text(scope, "chat"), "", "deleted draft stays absent")
	_eq(store.read_attachment(scope, "chat"), {}, "deleted attachment stays absent")
	_check(not FileAccess.file_exists(document), "empty draft document removed")
	_check(not FileAccess.file_exists(attachment), "attachment file removed")
	store = null


func _check_avatar_credentials(root: String, scope: String, logger: ClientLog) -> void:
	var secrets := preload("res://src/platform/windows_secret_protection.gd").new()
	var tokens := preload("res://src/storage/login_token_store.gd").new(secrets, root.path_join("credentials"), logger)
	var store := AvatarStore.new(root, logger, tokens)
	var path := root.path_join(scope).path_join("avatar-state.json")
	_eq(DirAccess.make_dir_recursive_absolute(path.get_base_dir()), OK, "create avatar scope")
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string('{"sync_token":"legacy-secret","revision":"r1","pending":{"user":{"image":null},"agent":{"image":null}}}')
	file.close()
	store.set_scope(SERVER, USERNAME)
	_eq(store.get_sync_token(), "", "legacy plaintext is never used")
	_check(not FileAccess.get_file_as_string(path).contains("legacy-secret"), "remove old plaintext")
	_check(store.has_pending("user") and not store.has_pending("agent"), "旧待办只保留本人重置")
	_eq(store.get_revision(), "", "忽略旧角色待办后强制检查服务端头像")
	_eq(store.set_sync_token("test-avatar-secret"), OK, "protect avatar credential")
	_eq(store.set_revision("r2"), OK, "persist avatar metadata")
	_check(not FileAccess.get_file_as_string(path).contains("test-avatar-secret"), "no plaintext in metadata")
	store = AvatarStore.new(root, logger, tokens)
	store.set_scope(SERVER, USERNAME)
	_eq(store.get_sync_token(), "test-avatar-secret", "decrypt after restart")
	store.set_scope(SERVER, "another")
	_eq(store.get_sync_token(), "", "different account cannot read token")
	store.set_scope(SERVER, USERNAME)
	_eq(store.clear_sync_token(), OK, "forget revoked token")
	_eq(store.get_sync_token(), "", "revocation persists")


func _check_avatars(root: String, scope: String, png: PackedByteArray, logger: ClientLog) -> void:
	var store: AvatarStore = AvatarStore.new(root, logger)
	store.set_scope(SERVER, USERNAME)
	for side: String in ["user", "agent"]:
		var saved: Dictionary = store.save_side(side, png)
		_check(saved.get("ok", false), "save avatar " + side)
		_check(FileAccess.file_exists(root.path_join(scope).path_join(side + ".png")), "avatar PNG persisted")
	store = AvatarStore.new(root, logger)
	store.set_scope(SERVER, USERNAME)
	for side: String in ["user", "agent"]:
		_check(store.has_avatar(side), "new store sees avatar " + side)
		var texture: Texture2D = store.load_texture(side)
		_check(texture != null, "load persisted avatar texture")
		if texture != null:
			_eq(texture.get_width(), texture.get_height(), "avatar is square")
		texture = null
	store.set_scope("https://second.test", USERNAME)
	_check(store.first_pending_side().is_empty(), "same id on another server never uploads previous avatars")
	store.set_scope(SERVER, USERNAME)
	_eq(store.clear_side("user"), OK, "delete user avatar")
	_check(not store.has_avatar("user"), "user avatar absent after clear")
	_check(store.has_avatar("agent"), "clearing one side preserves the other")
	_eq(store.clear_side("agent"), OK, "delete agent avatar")
	store = AvatarStore.new(root, logger)
	store.set_scope(SERVER, USERNAME)
	_check(not store.has_avatar("user") and not store.has_avatar("agent"), "deleted avatars stay absent")
	store = null


func _check_dynamics(root: String, scope: String) -> void:
	var database: Database = Database.new()
	_check(database.open(root, scope).get("ok", false), "open dynamics database")
	var stamp: String = Time.get_datetime_string_from_system().replace("T", " ")
	var post: Dictionary = {
		"id": "post-1", "created_at": stamp, "author_type": "agent", "content": "cached post",
		"allow_comment": true, "comment_count": 1,
	}
	_check(database.execute("dynamics_save_posts", {"scope": scope, "rows": [post]}).get("ok", false),
		"save dynamics post")
	var comment: Dictionary = {
		"id": "comment-1", "dynamic_id": "post-1", "created_at": stamp,
		"author_type": "agent", "content": "cached comment",
	}
	_check(database.execute("dynamics_save_comments", {
		"scope": scope, "post_id": "post-1", "rows": [comment], "cursor": "next", "mark_synced": true,
	}).get("ok", false), "save dynamics comment")
	_eq(database.close(), OK, "close dynamics writer")
	_check(database.open(root, scope).get("ok", false), "reopen dynamics reader")
	var feed: Dictionary = database.execute("dynamics_load", {"scope": scope})
	var posts: Array[Dictionary] = []
	posts.assign(feed.get("data", {}).get("posts", []))
	_eq(posts.size(), 1, "persisted feed contains post")
	if posts.size() == 1:
		_eq(posts[0].get("content", ""), "cached post", "post content restored")
	var comments: Dictionary = database.execute("dynamics_load", {"scope": scope, "post_id": "post-1"})
	var rows: Array[Dictionary] = []
	rows.assign(comments.get("data", {}).get("comments", []))
	_eq(rows.size(), 1, "persisted comments restored")
	if rows.size() == 1:
		_eq(rows[0].get("content", ""), "cached comment", "comment content restored")
	_eq(comments.get("data", {}).get("comment_state", {}).get("cursor", ""), "next", "comment cursor persists")
	_check(database.execute("dynamics_mark_read", {"scope": scope, "post_id": "post-1"}).get("ok", false),
		"mark cached post read")
	_eq(database.execute("dynamics_load", {"scope": scope}).get("data", {}).get("unread_count", -1), 0,
		"read watermark clears badge")
	_prune_post(database, scope, post)
	_eq(database.close(), OK, "close dynamics database")
	database = null


func _prune_post(database: Database, scope: String, post: Dictionary) -> void:
	var replacement: Dictionary = post.duplicate(true)
	replacement["id"] = "post-2"
	_check(database.execute("dynamics_save_posts", {
		"scope": scope, "rows": [replacement], "prune": true,
	}).get("ok", false), "refresh removes missing post")
	var rows: Array[Dictionary] = []
	rows.assign(database.execute("dynamics_load", {"scope": scope}).get("data", {}).get("posts", []))
	_eq(rows.size(), 1, "refresh retains replacement only")
	if rows.size() == 1:
		_eq(rows[0].get("id", ""), "post-2", "old post deleted")
	_eq(database.execute("dynamics_load", {"scope": scope, "post_id": "post-1"}).get("code", ""),
		"POST_MISSING", "deleted dynamics post no longer readable")
