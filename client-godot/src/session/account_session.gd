extends Node
const Defaults = preload("res://src/network/network_defaults.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const AccountScope = preload("res://src/domain/account_scope.gd")
const Events = preload("res://src/logging/log_events.gd")
const ConnectivityProbe = preload("res://src/network/connectivity_probe.gd")
const AgreementApi = preload("res://src/network/agreement_api.gd")
const RegistrationFlow = preload("res://src/session/registration_flow.gd")
signal changed(state: Dictionary)
signal interaction_requested(kind: String, context: Dictionary)
const StorageService = preload("res://src/storage/storage_service.gd")
const DEFAULT_SERVER := Defaults.DEFAULT_SERVER
var _api: Node
var _storage: StorageService
var _profile := {"version":2,"server":DEFAULT_SERVER,"username":"","accounts":[]}
var _session: Dictionary = {}
var _busy := false
var _generation := 0
var _storage_error := false
var _storage_ready := true
var _logger: RefCounted
var _probe: Node
var _agreements: Node
var _registration: RefCounted
var _agreement_context: Dictionary = {}

func _init(api: Node, storage: StorageService, logger: RefCounted, agreements: Node = null) -> void:
	_api = api
	_storage = storage
	_logger = logger
	add_child(api)
	_agreements = agreements if agreements != null else AgreementApi.new(Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS, logger)
	add_child(_agreements)
	_registration = RegistrationFlow.new(api, _agreements, storage)
	_probe = ConnectivityProbe.new(logger)
	add_child(_probe)
	_load_profile()

func _load_profile() -> void:
	var loaded := _storage.read_login_profile()
	if not loaded.ok:
		_storage_error = true
		_storage_ready = false
		return
	var data: Dictionary = loaded.data
	if data.is_empty(): return
	if not data.get("server") is String or not data.get("username") is String:
		_storage_error = true
		_storage_ready = false
		return
	var server := ServerAddress.normalize(data.server)
	if not data.has("version") and data.get("remember") is bool:
		_migrate_profile(data, server)
		return
	if not _valid_profile_shape(data, server):
		_storage_error = true
		_storage_ready = false
		return
	var accounts := _profile_accounts(data.accounts)
	if not _storage_ready:
		_storage_error = true
		return
	_profile = {"version":2,"server":server,"username":data.username,"accounts":accounts}
func get_login_defaults() -> Dictionary:
	var entry := _entry(_profile.server, _profile.username)
	return {"server":_profile.server,"username":_profile.username,"remember":entry.get("remember",false),"auto_login":entry.get("auto_login",false),"storage_error":_storage_error}

func get_history(server: String = "") -> Array:
	var address: String = _profile.server if server.is_empty() else ServerAddress.normalize(server)
	var entries: Array = _profile.accounts.filter(func(entry): return entry.server == address).duplicate(true)
	entries.sort_custom(func(a,b): return float(a.last_used) > float(b.last_used))
	return entries

func select_account(username: String) -> Dictionary:
	if _busy: return _result(false, "BUSY")
	if _entry(_profile.server, username).is_empty(): return _result(false, "INVALID_INPUT")
	var profile := _profile.duplicate(true)
	profile.username = username
	var result := _persist(profile)
	_emit("ACCOUNT_SELECTED", result != OK)
	_log_security("select_account", "success" if result == OK else "failure",
		"ACCOUNT_SELECTED" if result == OK else "STORAGE_ERROR", _profile.server, username,
		"" if result == OK else error_string(result))
	return _result(result == OK, "ACCOUNT_SELECTED" if result == OK else "STORAGE_ERROR", result != OK)

func set_login_options(username: String, remember: bool, auto_login: bool) -> Dictionary:
	if _busy: return _result(false, "BUSY")
	var profile := _profile.duplicate(true)
	var index := _index(profile.accounts, profile.server, username)
	if index < 0: return _result(false, "INVALID_INPUT")
	remember = remember or auto_login
	if not remember and _storage.forget_login_token(profile.server, username) != OK:
		_emit("STORAGE_ERROR", true)
		return _result(false, "STORAGE_ERROR", true)
	return _apply_login_options(profile, index, username, remember, auto_login)

func _apply_login_options(profile: Dictionary, index: int, username: String, remember: bool,
		auto_login: bool) -> Dictionary:
	profile.accounts[index].remember = remember
	profile.accounts[index].auto_login = auto_login and remember
	var result := _persist(profile)
	var failed := result != OK
	_emit("OPTIONS_CHANGED", failed)
	_log_security("options", "failure" if failed else "success", "STORAGE_ERROR" if failed else "OPTIONS_CHANGED",
		_profile.server, username, error_string(result) if failed else "")
	return _result(not failed, "STORAGE_ERROR" if failed else "OPTIONS_CHANGED", failed)

func remove_account(username: String) -> Dictionary:
	if _busy: return _result(false, "BUSY")
	var profile := _profile.duplicate(true)
	var index := _index(profile.accounts, profile.server, username)
	if index < 0: return _result(false, "INVALID_INPUT")
	if _storage.forget_login_token(profile.server, username) != OK:
		_emit("STORAGE_ERROR", true)
		return _result(false, "STORAGE_ERROR", true)
	profile.accounts.remove_at(index)
	if profile.username == username: profile.username = ""
	var result := _persist(profile)
	_emit("ACCOUNT_REMOVED", result != OK)
	_log_security("remove_account", "success" if result == OK else "failure",
		"ACCOUNT_REMOVED" if result == OK else "STORAGE_ERROR", _profile.server, username,
		"" if result == OK else error_string(result))
	return _result(result == OK, "ACCOUNT_REMOVED" if result == OK else "STORAGE_ERROR", result != OK)

func set_server(address: String) -> Dictionary:
	if _busy or not _agreement_context.is_empty(): return _result(false, "BUSY")
	_busy = true
	var generation := _generation
	_emit("CHECKING_SERVER")
	var response: Dictionary = await _api.probe_server(address)
	_busy = false
	response.storage_error = false
	if generation != _generation: response = _result(false, "CANCELLED")
	if response.ok:
		var profile := _profile.duplicate(true)
		profile.server = ServerAddress.normalize(address)
		var history := get_history(profile.server)
		profile.username = "" if history.is_empty() else history[0].username
		if _persist(profile) != OK: response = _result(false, "STORAGE_ERROR", true)
		else: response.code = "SERVER_CHANGED"
	_emit(response.code, response.storage_error, str(response.get("detail", "")))
	_log_security("change_server", "success" if response.ok else "failure", response.code, address, "",
		str(response.get("detail", "")))
	return response

## 只读连通性探测：不写档案、不改会话；失败也不影响登录状态。
func probe_connectivity(address: String) -> Dictionary:
	if _probe == null:
		return {"ok":false, "cancelled":true, "baseline":{}, "target":{}, "verdict":"cancelled"}
	return await _probe.run(address)

func cancel_probe() -> void:
	if _probe != null:
		_probe.cancel()

func perform(operation: String, server: String, fields: Dictionary, remember: bool = false, auto_login: bool = false) -> Dictionary:
	if _busy or not _agreement_context.is_empty(): return _result(false, "BUSY")
	# 切换账号/重试登录只结束当前会话，不删除旧账号的 remember/token。
	# 只有用户显式 logout() 才允许清除持久化凭据。
	if not _session.is_empty(): _end_active_session()
	remember = remember or auto_login
	_busy = true
	var generation := _generation
	_emit("PENDING")
	var response: Dictionary
	if operation == "register":
		response = await _registration.prepare(server, fields.duplicate(true))
	else:
		response = await _api.request(operation, server, fields.duplicate(true))
	_busy = false
	response.storage_error = response.get("storage_error", false)
	if generation != _generation: response = _result(false, "CANCELLED")
	_capture_agreement(operation, server, fields, remember, auto_login, response)
	_apply_response(operation, server, fields, remember, auto_login, response)
	_emit(response.code, response.storage_error, str(response.get("detail", "")))
	_log_security(operation, "success" if response.ok else "failure", response.code, server,
		str(fields.get("username", "")), str(response.get("detail", "")))
	_present_interaction(response)
	return response

func _apply_response(operation: String, server: String, fields: Dictionary, remember: bool,
		auto_login: bool, response: Dictionary) -> void:
	if response.ok:
		_accept_account(operation, server, fields, remember, auto_login, response)
	elif operation == "auto_login" and response.code == "AUTH_REJECTED":
		response.storage_error = _forget_options(ServerAddress.normalize(server), str(fields.get("username", ""))) != OK

func _capture_agreement(operation: String, server: String, fields: Dictionary, remember: bool,
		auto_login: bool, response: Dictionary) -> void:
	if response.code not in ["AGREEMENT_REQUIRED", "REGISTRATION_RESUME_REQUIRED"]: return
	if operation != "register" and str(response.get("agreement_version", "")).is_empty():
		response.code = "INVALID_RESPONSE"
		return
	_agreement_context = {"operation":operation, "server":server, "fields":fields.duplicate(true),
		"remember":remember, "auto_login":auto_login}

func _present_interaction(response: Dictionary) -> void:
	var kind: String = {"AGREEMENT_REQUIRED":"agreement", "REGISTRATION_RESUME_REQUIRED":"resume",
		"REGISTRATION_LOGIN_REQUIRED":"login_confirmation"}.get(response.code, "")
	if kind.is_empty(): return
	response.interaction = true
	var context: Dictionary = _registration.public_context() if _agreement_context.get("operation", "register") == "register" else {
		"server":_agreement_context.server, "username":_agreement_context.fields.username}
	context.purpose = _agreement_context.get("operation", "register")
	interaction_requested.emit(kind, context)

func resume_registration() -> Dictionary:
	if _busy or _agreement_context.is_empty(): return _result(false, "BUSY")
	var context := _agreement_context.duplicate(true)
	var generation := _generation
	_busy = true
	_emit("PENDING")
	var response: Dictionary = await _registration.resume_pending()
	_busy = false
	if generation != _generation: response = _result(false, "CANCELLED")
	response.storage_error = response.get("storage_error", false)
	if response.ok:
		_accept_account("register", context.server, context.fields, false, false, response)
		_agreement_context.clear()
	_emit(response.code, response.storage_error, str(response.get("detail", "")))
	_log_security("register", "success" if response.ok else "failure", response.code, context.server,
		str(context.fields.get("username", "")), str(response.get("detail", "")))
	_present_interaction(response)
	return response

func complete_agreement(version: String) -> Dictionary:
	if _busy or _agreement_context.is_empty(): return _result(false, "BUSY")
	var context := _agreement_context.duplicate(true)
	var generation := _generation
	_busy = true
	_emit("PENDING")
	var response: Dictionary
	if context.operation == "register":
		response = await _registration.submit(version)
	else:
		response = await _sign_and_login(context, version)
	_busy = false
	if generation != _generation: response = _result(false, "CANCELLED")
	response.storage_error = response.get("storage_error", false)
	if response.ok:
		_accept_account(context.operation, context.server, context.fields, context.remember, context.auto_login, response)
		_agreement_context.clear()
	elif int(response.get("status", 0)) == 401:
		if context.operation == "auto_login":
			response.storage_error = _forget_options(context.server, context.fields.username) != OK
		_agreement_context.clear()
	_emit(response.code, response.storage_error, str(response.get("detail", "")))
	_log_security(context.operation, "success" if response.ok else "failure", response.code, context.server,
		str(context.fields.get("username", "")), str(response.get("detail", "")))
	return response

func _sign_and_login(context: Dictionary, version: String) -> Dictionary:
	var credential: Dictionary = context.fields.duplicate(true)
	credential.kind = "auto_login" if context.operation == "auto_login" else "password"
	var response: Dictionary = await _api.accept_agreement(context.server, version, credential)
	if not response.ok: return response
	return await _api.request(context.operation, context.server, context.fields)

func cancel_agreement() -> bool:
	if _busy: return false
	_agreement_context.clear()
	_registration.cancel()
	return true

func discard_registration(request_id: String) -> Dictionary:
	if _busy: return _result(false, "BUSY")
	var response: Dictionary = _registration.discard_conflict(request_id)
	if response.ok: _agreement_context.clear()
	return response

func registration_context() -> Dictionary:
	return _registration.public_context()

func fetch_agreement(server: String) -> Dictionary:
	return await _agreements.fetch_document(server)

func cancel_agreement_document() -> void:
	_agreements.cancel()


func _end_active_session() -> void:
	cancel()
	_session.clear()
func resume() -> Dictionary:
	var defaults := get_login_defaults()
	if not defaults.auto_login or not defaults.remember or defaults.username.is_empty():
		if _storage_error: _emit("STORAGE_ERROR", true)
		return _result(false, "NO_SAVED_LOGIN", _storage_error)
	return await login_saved(defaults.username)

func login_saved(username: String) -> Dictionary:
	if _busy: return _result(false, "BUSY")
	var entry := _entry(_profile.server, username)
	if entry.is_empty() or not entry.remember: return _result(false, "NO_SAVED_LOGIN")
	if not _storage_ready:
		_emit("STORAGE_ERROR", true)
		return _result(false, "STORAGE_ERROR", true)
	var stored := _storage.read_login_token(_profile.server, username)
	if not stored.ok:
		var error := _forget_options(_profile.server, username)
		_emit("CREDENTIAL_UNAVAILABLE", error != OK)
		_log_security("login_saved", "failure", "CREDENTIAL_UNAVAILABLE", _profile.server, username,
			str(stored.get("detail", "")))
		return _result(false, "CREDENTIAL_UNAVAILABLE", error != OK)
	_log_security("login_saved", "success", "OK", _profile.server, username)
	return await perform("auto_login", _profile.server, {"username":username,"token":stored.token}, true, entry.auto_login)

func cancel() -> void:
	_generation += 1
	_api.cancel()
	_agreements.cancel()
	_agreement_context.clear()
	_registration.cancel()
	cancel_probe()

func logout() -> Error:
	cancel()
	var server: String = _session.get("server", _profile.server)
	var username: String = _session.get("username", _profile.username)
	_session.clear()
	var result := _forget_options(server, username)
	_emit("LOGGED_OUT", result != OK)
	_log_security("logout", "success" if result == OK else "failure",
		"LOGGED_OUT" if result == OK else "STORAGE_ERROR", server, username,
		"" if result == OK else error_string(result))
	return result

func get_session() -> Dictionary:
	return _session.duplicate(true)

func _forget_options(server: String, username: String) -> Error:
	var removed := _storage.forget_login_token(server, username) if not username.is_empty() else OK
	var profile := _profile.duplicate(true)
	var index := _index(profile.accounts, server, username)
	if index >= 0:
		profile.accounts[index].remember = false
		profile.accounts[index].auto_login = false
	var saved := _persist(profile)
	_disable_memory(server, username)
	return removed if removed != OK else saved

func _disable_memory(server: String, username: String) -> void:
	var index := _index(_profile.accounts, server, username)
	if index >= 0:
		_profile.accounts[index].remember = false
		_profile.accounts[index].auto_login = false

func _entry(server: String, username: String) -> Dictionary:
	var index := _index(_profile.accounts, server, username)
	return {} if index < 0 else _profile.accounts[index]

func _index(accounts: Array, server: String, username: String) -> int:
	for index in accounts.size():
		if accounts[index].server == server and accounts[index].username == username: return index
	return -1

func _persist(profile: Dictionary) -> Error:
	if not _storage_ready: return ERR_INVALID_DATA
	var result := _storage.write_login_profile(profile)
	_storage_error = result != OK
	if result == OK: _profile = profile
	return result

func _emit(code: String, storage_error: bool = false, detail: String = "") -> void:
	_storage_error = storage_error or not _storage_ready
	changed.emit({"phase":"busy" if _busy else ("signed_in" if not _session.is_empty() else "signed_out"),
		"code":code, "storage_error":_storage_error, "detail":detail})

func _result(ok: bool, code: String, storage_error: bool = false) -> Dictionary:
	return {"ok":ok,"code":code,"storage_error":storage_error}

func _log_security(action: String, outcome: String, code: String, server: String, username: String,
		detail: String = "") -> void:
	Events.security_auth(_logger, action, outcome, code, ServerAddress.normalize(server), username, detail)

func _exit_tree() -> void:
	cancel()

func _migrate_profile(data: Dictionary, server: String) -> void:
	var migrated := {"version":2,"server":DEFAULT_SERVER if server.is_empty() else server,"username":data.username,"accounts":[]}
	if not data.username.is_empty():
		var remember: bool = data.remember and not server.is_empty()
		migrated.accounts.append({"server":migrated.server,"username":data.username,"remember":remember,"auto_login":remember,"last_used":0})
	_profile = migrated
	_storage_error = _storage.write_login_profile(migrated) != OK
	_storage_ready = not _storage_error
	return

func _profile_accounts(entries: Array) -> Array:
	var accounts: Array = []
	var keys: Dictionary = {}
	for entry in entries:
		if not _valid_account_entry(entry):
			_storage_ready = false
			break
		var address := ServerAddress.normalize(entry.server)
		var key := AccountScope.compute_key(address, entry.username)
		if address.is_empty() or entry.username.is_empty() or keys.has(key) or not is_finite(float(entry.last_used)):
			_storage_ready = false
			break
		keys[key] = true
		accounts.append({"server":address,"username":entry.username,"remember":entry.remember,"auto_login":entry.auto_login and entry.remember,"last_used":entry.last_used})
	return accounts

func _valid_account_entry(entry: Variant) -> bool:
	if not entry is Dictionary or not entry.get("server") is String or not entry.get("username") is String:
		return false
	return entry.get("remember") is bool and entry.get("auto_login") is bool and (entry.get("last_used") is int or entry.get("last_used") is float)

func _accept_account(operation: String, server: String, fields: Dictionary, remember: bool, auto_login: bool, response: Dictionary) -> void:
	var address := ServerAddress.normalize(server)
	var username: String = fields.get("username", fields.get("new_username", ""))
	var profile := _profile.duplicate(true)
	profile.server = address
	profile.username = username
	if operation in ["login", "auto_login"]:
		_accept_login(profile, address, username, remember, auto_login, response)
	if _persist(profile) != OK: response.storage_error = true
	if response.storage_error and operation in ["login", "auto_login"]:
		var forget_err := _storage.forget_login_token(address, username)
		if forget_err != OK:
			_logger.record_as("business", "account_state", {
				"phase": "cleanup", "code": "STORAGE_ERROR",
				"detail": "forget_login_token failed: %s" % error_string(forget_err), "level": "WARN"})
		_disable_memory(address, username)

func _accept_login(profile: Dictionary, address: String, username: String, remember: bool, auto_login: bool, response: Dictionary) -> void:
	_session = response.data.duplicate(true)
	_session.server = address
	_session.username = username
	var stored := ERR_UNAVAILABLE
	if _storage_ready:
		stored = _storage.save_login_token(address, username, _session.login_token) if remember else _storage.forget_login_token(address, username)
	response.storage_error = stored != OK or response.get("storage_error", false)
	if _registration.settle_login(address, username) != OK: response.storage_error = true
	var index := _index(profile.accounts, address, username)
	if index >= 0: profile.accounts.remove_at(index)
	profile.accounts.push_front({"server":address,"username":username,"remember":remember and stored == OK,"auto_login":auto_login and stored == OK,"last_used":Time.get_unix_time_from_system()})

func _valid_profile_shape(data: Dictionary, server: String) -> bool:
	return data.get("version") == 2 and not server.is_empty() and data.get("accounts") is Array
