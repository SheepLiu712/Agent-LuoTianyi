extends RefCounted
## 唯一的服务装配根：不做全局查找，也不承担业务状态迁移。
const AccountScope = preload("res://src/domain/account_scope.gd")

var account: Node
var chat: Node
var models: Node
var dynamics: Node
var executor: Node
var data_transfer: Node
var storage_worker: Node
var persistence: RefCounted
var scope_session: RefCounted
var dynamics_persistence: RefCounted
var media_migration: Node
var avatar: Node
var cache: RefCounted
var storage: RefCounted
var log: RefCounted
var drafts: RefCounted
var settings: Resource
var dynamics_settings: Resource
var ui_style: RefCounted
var _data_root := ""

static func create_geometry(layout_path: String) -> Resource:
	return preload("res://src/storage/window_geometry.gd").new(layout_path.get_base_dir().path_join("window-geometry.cfg"))

func _init(layout_path: String, runtime: Resource) -> void:
	settings = preload("res://src/storage/godot_settings_store.gd").new(layout_path)
	dynamics_settings = preload("res://src/storage/godot_settings_store.gd").new(layout_path.get_base_dir().path_join("dynamics-window.cfg"))
	ui_style = preload("res://src/application/ui_style.gd").new()
	ui_style.configure(settings)
	log = preload("res://src/storage/client_log.gd").new("user://logs" if layout_path == "user://window_layout.cfg" else layout_path.get_base_dir().path_join("logs"),8*1024*1024,runtime)

func mount(host: Node, injected_account: Node, layout_path: String, encryption: Resource, secrets: Resource, decoder_factory: Resource) -> void:
	var data_root := layout_path.get_base_dir()
	_data_root = data_root
	drafts = preload("res://src/storage/draft_store.gd").new(data_root.path_join("drafts"),log)
	var credentials = preload("res://src/storage/credential_store.gd").new(secrets,data_root.path_join("accounts"),log)
	storage = preload("res://src/storage/godot_storage_service.gd").new(data_root.path_join("account.cfg"),credentials)
	account = injected_account
	if account == null:
		account = preload("res://src/session/account_session.gd").new(preload("res://src/network/account_api.gd").new(encryption,15.0,log),storage,log)
	host.add_child(account)
	models = preload("res://src/session/model_settings.gd").new(preload("res://src/network/json_request.gd").new(15.0,8*1024*1024,log),preload("res://src/storage/model_store.gd").new(secrets,data_root.path_join("models"),log),log)
	host.add_child(models)
	cache = preload("res://src/storage/audio_cache.gd").new(data_root.path_join("audio"),log)
	var images = preload("res://src/storage/history_images.gd").new(data_root.path_join("images"),log)
	# 目录随登录切换而变，所以用取数回调；Python 来源只由用户显式选择。
	media_migration = preload("res://src/storage/python_media_migration.gd").new()
	media_migration.bind(
		func() -> String: return cache.get_directory(),
		func() -> String: return images.get_directory())
	media_migration.set_settings(settings)
	media_migration.set_scope_provider(func(): return account.get_session())
	media_migration.set_logger(log)
	host.add_child(media_migration)
	images.set_local_source(func() -> String: return media_migration.get_images_directory())
	# 连接只属于工作线程：装配层造线程与门面，会话层只拿门面。
	storage_worker = preload("res://src/storage/sqlite_worker.gd").new(func() -> RefCounted: return preload("res://src/storage/sqlite_history_database.gd").new(),log)
	host.add_child(storage_worker)
	storage_worker.start()
	# 聊天与动态共用同一条连接：ScopeSession 负责幂等打开账号作用域。
	scope_session = preload("res://src/storage/scope_session.gd").new(storage_worker)
	persistence = preload("res://src/session/message_persistence.gd").new(scope_session)
	dynamics_persistence = preload("res://src/session/dynamics_persistence.gd").new(scope_session)
	dynamics = preload("res://src/session/dynamics_controller.gd").new(log, dynamics_persistence)
	dynamics.set_history_root(data_root.path_join("history"))
	host.add_child(dynamics)
	var history = preload("res://src/session/history_sync.gd").new(
		preload("res://src/network/history_api.gd").new(15.0,log),persistence,log)
	var reading = preload("res://src/storage/reading_position.gd").new(data_root.path_join("reading"))
	executor = preload("res://src/session/model_executor.gd").new(models,log)
	var audio = preload("res://src/media/reply_audio.gd").new(log,Callable(),cache,decoder_factory)
	chat = preload("res://src/session/chat_session.gd").new(preload("res://src/network/websocket_transport.gd").new(Callable(),log),log,audio,history,reading,images,executor,persistence)
	chat.set_history_root(data_root.path_join("history"))
	chat.set_media_migration(media_migration)
	data_transfer = preload("res://src/session/data_transfer_controller.gd").new()
	host.add_child(data_transfer)
	if account.has_method("get_session"):
		data_transfer.start(account.get_session())
	media_migration.imported.connect(func(kind: String, ids: Array):
		if kind == "audio":
			chat.refresh_message_audio(ids)
		else:
			chat.refresh_message_images(ids))
	host.add_child(chat)
	# 头像存储与同步 API 都从装配根注入：会话层不负责选实现。
	var avatar_api = preload("res://src/network/avatar_api.gd").new(15.0,log)
	host.add_child(avatar_api)
	avatar = preload("res://src/session/avatar_profile.gd").new(
		preload("res://src/storage/avatar_store.gd").new(data_root.path_join("avatar"),log),log,avatar_api)
	host.add_child(avatar)
	chat.set_avatar(avatar)

func create_settings() -> Dictionary:
	var controller = preload("res://src/session/preferences_controller.gd").new(preload("res://src/network/json_request.gd").new(15.0,8*1024*1024,log),log)
	var window = preload("res://scenes/ui/windows/settings_window.tscn").instantiate()
	var session: Dictionary = account.get_session()
	var scope := "%s\n%s" % [str(session.get("server", "")), str(session.get("username", ""))]
	window.set_ui_style(ui_style)
	window.setup(controller,models,executor,chat.clear_cache,storage,cache.get_directory(),_data_root,settings,scope,data_transfer)
	window.set_data_transfer(data_transfer, func(): return account.get_session())
	window.reconnect_requested.connect(func(): reconnect_chat())
	window.set_media_migration(media_migration)
	window.set_avatar_source(avatar)
	var agreements = preload("res://src/network/agreement_api.gd").new(15.0, log)
	window.add_child(agreements)
	window.set_agreement_loader(func(): return await agreements.fetch_document(str(account.get_session().get("server", ""))))
	return {"window":window,"start":func(): controller.start(account.get_session())}

func create_dynamics() -> Dictionary:
	var window = preload("res://scenes/ui/windows/dynamics_window.tscn").instantiate()
	window.set_ui_style(ui_style)
	var session: Dictionary = account.get_session()
	var scope := AccountScope.key(str(session.get("server", "")), str(session.get("username", "")))
	window.setup(dynamics,dynamics_settings,drafts,scope)
	window.set_avatar_source(avatar)
	return {"window":window,"start":Callable()}


## 导入完成或恢复失败后，重建聊天连接并让历史从库与服务端重新取 state/epoch。
func reconnect_chat() -> bool:
	if chat == null or account == null:
		return false
	var session: Dictionary = account.get_session()
	if str(session.get("message_token", "")).is_empty():
		return false
	chat.stop()
	return chat.start(session) == OK

static func external_links() -> RefCounted:
	return preload("res://src/platform/godot_external_link_opener.gd").new()
