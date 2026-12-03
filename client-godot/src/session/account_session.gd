extends Node
## 管理账号档案、认证与协议续接；所有异步响应受账号代际与节点生命周期约束。

signal account_state_changed(state: Dictionary)
signal interaction_requested(kind: String, context: Dictionary)

enum AccountPhase { BUSY, SIGNED_IN, SIGNED_OUT }

const AccountApi = preload("res://src/network/account_api.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const PROFILE_VERSION := 2
const HTTP_UNAUTHORIZED := 401
const PHASE_NAMES: Dictionary[int, String] = {
	AccountPhase.BUSY: "busy",
	AccountPhase.SIGNED_IN: "signed_in",
	AccountPhase.SIGNED_OUT: "signed_out",
}
const Defaults = preload("res://src/network/network_defaults.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const AccountScope = preload("res://src/domain/account_scope.gd")
const LogEvents = preload("res://src/logging/log_events.gd")
const ConnectivityProbe = preload("res://src/network/connectivity_probe.gd")
const AgreementApi = preload("res://src/network/agreement_api.gd")
const RegistrationFlow = preload("res://src/session/registration_flow.gd")
const AccountStore = preload("res://src/storage/account_store.gd")
const CODE_ACCOUNT_REMOVED := "ACCOUNT_REMOVED"
const CODE_ACCOUNT_SELECTED := "ACCOUNT_SELECTED"
const CODE_AGREEMENT_REQUIRED := "AGREEMENT_REQUIRED"
const CODE_AUTH_REJECTED := "AUTH_REJECTED"
const CODE_BUSY := "BUSY"
const CODE_CANCELLED := "CANCELLED"
const CODE_CHECKING_SERVER := "CHECKING_SERVER"
const CODE_CREDENTIAL_UNAVAILABLE := "CREDENTIAL_UNAVAILABLE"
const CODE_INVALID_CONFIG := "INVALID_CONFIG"
const CODE_INVALID_INPUT := "INVALID_INPUT"
const CODE_INVALID_RESPONSE := "INVALID_RESPONSE"
const CODE_LOGGED_OUT := "LOGGED_OUT"
const CODE_NO_SAVED_LOGIN := "NO_SAVED_LOGIN"
const CODE_OK := "OK"
const CODE_OPTIONS_CHANGED := "OPTIONS_CHANGED"
const CODE_PENDING := "PENDING"
const CODE_REGISTRATION_LOGIN_REQUIRED := "REGISTRATION_LOGIN_REQUIRED"
const CODE_REGISTRATION_RESUME_REQUIRED := "REGISTRATION_RESUME_REQUIRED"
const CODE_SERVER_CHANGED := "SERVER_CHANGED"
const CODE_STORAGE_ERROR := "STORAGE_ERROR"

var _api: AccountApi
var _storage: AccountStore
var _profile := {
	"version": PROFILE_VERSION,
	"server": Defaults.get_default_server(),
	"username": "",
	"accounts": [],
}
var _session: Dictionary = {}
var _is_busy := false
var _generation := 0
var _has_storage_error := false
var _is_storage_ready := true
var _logger: ClientLog
var _probe: ConnectivityProbe
var _agreements: AgreementApi
var _registration: RegistrationFlow
var _agreement_context: Dictionary = {}
var _is_exiting := false


func _init(api: AccountApi, storage: AccountStore, logger: ClientLog, agreements: AgreementApi = null) -> void:
	_api = api
	_storage = storage
	_logger = logger
	if api.get_parent() == null:
		add_child(api)
	_agreements = agreements if agreements != null else AgreementApi.new(Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS, logger)
	if _agreements.get_parent() == null:
		add_child(_agreements)
	_registration = RegistrationFlow.new(api, _agreements, storage)
	_probe = ConnectivityProbe.new(logger)
	add_child(_probe)
	_load_profile()


func _exit_tree() -> void:
	_is_exiting = true
	cancel()


func get_login_defaults() -> Dictionary:
	var entry := _find_entry(_profile.get("server"), _profile.get("username"))
	return {
		"server": _profile.get("server"),
		"username": _profile.get("username"),
		"remember": entry.get("remember", false),
		"auto_login": entry.get("auto_login", false),
		"storage_error": _has_storage_error
	}


func get_history(server: String = "") -> Array[Dictionary]:
	var address: String = _profile.get("server", "") if server.is_empty() else ServerAddress.normalize(server)
	var entries: Array[Dictionary] = []
	for entry: Dictionary in _profile.get("accounts", []):
		if entry.get("server", "") == address:
			entries.append(entry.duplicate(true))
	entries.sort_custom(
		func(a: Dictionary, b: Dictionary) -> bool: return float(a.get("last_used", 0)) > float(b.get("last_used", 0))
	)
	return entries


func select_account(username: String) -> Dictionary:
	if _is_busy:
		return _result(false, CODE_BUSY)
	if _find_entry(_profile.get("server"), username).is_empty():
		return _result(false, CODE_INVALID_INPUT)
	var profile := _profile.duplicate(true)
	profile["username"] = username
	var result := _persist(profile)
	_emit(CODE_ACCOUNT_SELECTED, result != OK)
	_log_security(
		"select_account",
		"success" if result == OK else "failure",
		CODE_ACCOUNT_SELECTED if result == OK else CODE_STORAGE_ERROR,
		_profile.get("server"),
		username,
		"" if result == OK else error_string(result)
	)
	return _result(result == OK, CODE_ACCOUNT_SELECTED if result == OK else CODE_STORAGE_ERROR, result != OK)


func set_login_options(username: String, should_remember: bool, should_auto_login: bool) -> Dictionary:
	if _is_busy:
		return _result(false, CODE_BUSY)
	var profile := _profile.duplicate(true)
	var index := _find_account_index(profile.get("accounts", []), profile.get("server"), username)
	if index < 0:
		return _result(false, CODE_INVALID_INPUT)
	should_remember = should_remember or should_auto_login
	if not should_remember and _storage.forget_login_token(profile.get("server"), username) != OK:
		_emit(CODE_STORAGE_ERROR, true)
		return _result(false, CODE_STORAGE_ERROR, true)
	return _apply_login_options(profile, index, username, should_remember, should_auto_login)


func remove_account(username: String) -> Dictionary:
	if _is_busy:
		return _result(false, CODE_BUSY)
	var profile := _profile.duplicate(true)
	var index := _find_account_index(profile.get("accounts", []), profile.get("server"), username)
	if index < 0:
		return _result(false, CODE_INVALID_INPUT)
	if _storage.forget_login_token(profile.get("server"), username) != OK:
		_emit(CODE_STORAGE_ERROR, true)
		return _result(false, CODE_STORAGE_ERROR, true)
	profile.get("accounts", []).remove_at(index)
	if profile.get("username") == username:
		profile["username"] = ""
	var result := _persist(profile)
	_emit(CODE_ACCOUNT_REMOVED, result != OK)
	_log_security(
		"remove_account",
		"success" if result == OK else "failure",
		CODE_ACCOUNT_REMOVED if result == OK else CODE_STORAGE_ERROR,
		_profile.get("server"),
		username,
		"" if result == OK else error_string(result)
	)
	return _result(result == OK, CODE_ACCOUNT_REMOVED if result == OK else CODE_STORAGE_ERROR, result != OK)


func set_server_async(address: String) -> Dictionary:
	if _is_busy or not _agreement_context.is_empty():
		return _result(false, CODE_BUSY)
	_is_busy = true
	var generation := _generation
	_emit(CODE_CHECKING_SERVER)
	var response: Dictionary = await _api.probe_server_async(address)
	if generation != _generation or not is_inside_tree():
		return _result(false, CODE_CANCELLED)
	_is_busy = false
	response["storage_error"] = false
	if response.get("ok"):
		var profile := _profile.duplicate(true)
		profile["server"] = ServerAddress.normalize(address)
		var history := get_history(profile.get("server"))
		profile["username"] = "" if history.is_empty() else history[0].get("username")
		if _persist(profile) != OK:
			response = _result(false, CODE_STORAGE_ERROR, true)
		else:
			response["code"] = CODE_SERVER_CHANGED
	_emit(response.get("code"), response.get("storage_error"), str(response.get("detail", "")))
	_log_security(
		"change_server",
		"success" if response.get("ok") else "failure",
		response.get("code"),
		address,
		"",
		str(response.get("detail", ""))
	)
	return response


## 只读连通性探测：不写档案、不改会话；失败也不影响登录状态。
func probe_connectivity_async(address: String) -> Dictionary:
	if _probe == null:
		return {"ok": false, "cancelled": true, "baseline": {}, "target": {}, "verdict": "cancelled"}
	return await _probe.run_async(address)


func cancel_probe() -> void:
	if _probe != null:
		_probe.cancel()


func perform_auth_operation_async(
	operation: String,
	server: String,
	fields: Dictionary,
	should_remember: bool = false,
	should_auto_login: bool = false
) -> Dictionary:
	if _is_busy or not _agreement_context.is_empty():
		return _result(false, CODE_BUSY)
	# 切换账号/重试登录只结束当前会话，不删除旧账号的 remember/token。
	# 只有用户显式 logout() 才允许清除持久化凭据。
	if not _session.is_empty():
		_end_active_session()
	should_remember = should_remember or should_auto_login
	_is_busy = true
	var generation := _generation
	_emit(CODE_PENDING)
	var response: Dictionary
	if operation == "register":
		response = await _registration.prepare_async(server, fields.duplicate(true))
	else:
		response = await _api.request_async(operation, server, fields.duplicate(true))
	if generation != _generation or not is_inside_tree():
		return _result(false, CODE_CANCELLED)
	_is_busy = false
	response["storage_error"] = response.get("storage_error", false)
	_capture_agreement(operation, server, fields, should_remember, should_auto_login, response)
	_apply_response(operation, server, fields, should_remember, should_auto_login, response)
	_emit(response.get("code"), response.get("storage_error"), str(response.get("detail", "")))
	_log_security(
		operation,
		"success" if response.get("ok") else "failure",
		response.get("code"),
		server,
		str(fields.get("username", "")),
		str(response.get("detail", ""))
	)
	_present_interaction(response)
	return response


func resume_registration_async() -> Dictionary:
	if _is_busy or _agreement_context.is_empty():
		return _result(false, CODE_BUSY)
	var context := _agreement_context.duplicate(true)
	var generation := _generation
	_is_busy = true
	_emit(CODE_PENDING)
	var response: Dictionary = await _registration.resume_pending_async()
	if generation != _generation or not is_inside_tree():
		return _result(false, CODE_CANCELLED)
	_is_busy = false
	response["storage_error"] = response.get("storage_error", false)
	if response.get("ok"):
		_accept_account("register", context.get("server"), context.get("fields", {}), false, false, response)
		_agreement_context.clear()
	_emit(response.get("code"), response.get("storage_error"), str(response.get("detail", "")))
	_log_security(
		"register",
		"success" if response.get("ok") else "failure",
		response.get("code"),
		context.get("server"),
		str(context.get("fields", {}).get("username", "")),
		str(response.get("detail", ""))
	)
	_present_interaction(response)
	return response


func complete_agreement_async(version: String) -> Dictionary:
	if _is_busy or _agreement_context.is_empty():
		return _result(false, CODE_BUSY)
	var context := _agreement_context.duplicate(true)
	var generation := _generation
	_is_busy = true
	_emit(CODE_PENDING)
	var response: Dictionary
	if context.get("operation") == "register":
		response = await _registration.submit_async(version)
	else:
		response = await _sign_and_login_async(context, version)
	if generation != _generation or not is_inside_tree():
		return _result(false, CODE_CANCELLED)
	_is_busy = false
	response["storage_error"] = response.get("storage_error", false)
	if response.get("ok"):
		_accept_account(
			context.get("operation"),
			context.get("server"),
			context.get("fields", {}),
			context.get("remember"),
			context.get("auto_login"),
			response
		)
		_agreement_context.clear()
	elif int(response.get("status", 0)) == HTTP_UNAUTHORIZED:
		if context.get("operation") == "auto_login":
			response["storage_error"] = (
				_forget_options(context.get("server"), context.get("fields", {}).get("username")) != OK
			)
		_agreement_context.clear()
	_emit(response.get("code"), response.get("storage_error"), str(response.get("detail", "")))
	_log_security(
		context.get("operation"),
		"success" if response.get("ok") else "failure",
		response.get("code"),
		context.get("server"),
		str(context.get("fields", {}).get("username", "")),
		str(response.get("detail", ""))
	)
	return response


func cancel_agreement() -> bool:
	if _is_busy:
		return false
	_agreement_context.clear()
	_registration.cancel()
	return true


func discard_registration(request_id: String) -> Dictionary:
	if _is_busy:
		return _result(false, CODE_BUSY)
	var response: Dictionary = _registration.discard_conflict(request_id)
	if response.get("ok"):
		_agreement_context.clear()
	return response


func get_registration_context() -> Dictionary:
	return _registration.public_context()


func fetch_agreement_async(server: String) -> Dictionary:
	return await _agreements.fetch_document_async(server)


func cancel_agreement_document() -> void:
	_agreements.cancel()


func resume_saved_login_async() -> Dictionary:
	var defaults := get_login_defaults()
	if not defaults.get("auto_login") or not defaults.get("remember") or defaults.get("username").is_empty():
		if _has_storage_error:
			_emit(CODE_STORAGE_ERROR, true)
		return _result(false, CODE_NO_SAVED_LOGIN, _has_storage_error)
	return await login_saved_async(defaults.get("username"))


func login_saved_async(username: String) -> Dictionary:
	if _is_busy:
		return _result(false, CODE_BUSY)
	var entry := _find_entry(_profile.get("server"), username)
	if entry.is_empty() or not entry.get("remember"):
		return _result(false, CODE_NO_SAVED_LOGIN)
	if not _is_storage_ready:
		_emit(CODE_STORAGE_ERROR, true)
		return _result(false, CODE_STORAGE_ERROR, true)
	var stored := _storage.read_login_token(_profile.get("server"), username)
	if not stored.get("ok"):
		var error := _forget_options(_profile.get("server"), username)
		_emit(CODE_CREDENTIAL_UNAVAILABLE, error != OK)
		_log_security(
			"login_saved",
			"failure",
			CODE_CREDENTIAL_UNAVAILABLE,
			_profile.get("server"),
			username,
			str(stored.get("detail", ""))
		)
		return _result(false, CODE_CREDENTIAL_UNAVAILABLE, error != OK)
	_log_security("login_saved", "success", CODE_OK, _profile.get("server"), username)
	return await perform_auth_operation_async(
		"auto_login",
		_profile.get("server"),
		{"username": username, "token": stored.get("token")},
		true,
		entry.get("auto_login")
	)


func cancel() -> void:
	_generation += 1
	_is_busy = false
	_api.cancel()
	_agreements.cancel()
	_agreement_context.clear()
	_registration.cancel()
	cancel_probe()


func logout() -> Error:
	cancel()
	var server: String = _session.get("server", _profile.get("server"))
	var username: String = _session.get("username", _profile.get("username"))
	_session.clear()
	var result := _forget_options(server, username)
	_emit(CODE_LOGGED_OUT, result != OK)
	_log_security(
		"logout",
		"success" if result == OK else "failure",
		CODE_LOGGED_OUT if result == OK else CODE_STORAGE_ERROR,
		server,
		username,
		"" if result == OK else error_string(result)
	)
	return result


func get_session() -> Dictionary:
	return _session.duplicate(true)


func _load_profile() -> void:
	var loaded := _storage.read_login_profile()
	if not loaded.get("ok"):
		_has_storage_error = true
		_is_storage_ready = false
		return
	var data: Dictionary = loaded.get("data", {})
	if data.is_empty():
		return
	if not data.get("server") is String or not data.get("username") is String:
		_has_storage_error = true
		_is_storage_ready = false
		return
	var server := ServerAddress.normalize(data.get("server"))
	if not data.has("version") and data.get("remember") is bool:
		_migrate_profile(data, server)
		return
	if not _valid_profile_shape(data, server):
		_has_storage_error = true
		_is_storage_ready = false
		return
	var parsed := _parse_profile_accounts(data.get("accounts", []))
	if not parsed.get("ok", false):
		_has_storage_error = true
		_is_storage_ready = false
		return
	_profile = {
		"version": PROFILE_VERSION,
		"server": server,
		"username": data.get("username", ""),
		"accounts": parsed.get("accounts", [])
	}


func _apply_login_options(
	profile: Dictionary, index: int, username: String, should_remember: bool, should_auto_login: bool
) -> Dictionary:
	profile["accounts"][index]["remember"] = should_remember
	profile["accounts"][index]["auto_login"] = should_auto_login and should_remember
	var result := _persist(profile)
	var has_failed := result != OK
	_emit(CODE_OPTIONS_CHANGED, has_failed)
	_log_security(
		"options",
		"failure" if has_failed else "success",
		CODE_STORAGE_ERROR if has_failed else CODE_OPTIONS_CHANGED,
		_profile.get("server"),
		username,
		error_string(result) if has_failed else ""
	)
	return _result(not has_failed, CODE_STORAGE_ERROR if has_failed else CODE_OPTIONS_CHANGED, has_failed)


func _apply_response(
	operation: String,
	server: String,
	fields: Dictionary,
	should_remember: bool,
	should_auto_login: bool,
	response: Dictionary
) -> void:
	if response.get("ok"):
		_accept_account(operation, server, fields, should_remember, should_auto_login, response)
	elif operation == "auto_login" and response.get("code") == CODE_AUTH_REJECTED:
		response["storage_error"] = (
			_forget_options(ServerAddress.normalize(server), str(fields.get("username", ""))) != OK
		)


func _capture_agreement(
	operation: String,
	server: String,
	fields: Dictionary,
	should_remember: bool,
	should_auto_login: bool,
	response: Dictionary
) -> void:
	if response.get("code") not in [CODE_AGREEMENT_REQUIRED, CODE_REGISTRATION_RESUME_REQUIRED]:
		return
	if operation != "register" and str(response.get("agreement_version", "")).is_empty():
		response["code"] = CODE_INVALID_RESPONSE
		return
	_agreement_context = {
		"operation": operation,
		"server": server,
		"fields": fields.duplicate(true),
		"remember": should_remember,
		"auto_login": should_auto_login
	}


func _present_interaction(response: Dictionary) -> void:
	var kind: String = (
		{
			CODE_AGREEMENT_REQUIRED: "agreement",
			CODE_REGISTRATION_RESUME_REQUIRED: "resume",
			CODE_REGISTRATION_LOGIN_REQUIRED: "login_confirmation"
		}
		. get(response.get("code"), "")
	)
	if kind.is_empty():
		return
	response["interaction"] = true
	var context: Dictionary = (
		_registration.public_context()
		if _agreement_context.get("operation", "register") == "register"
		else {
			"server": _agreement_context.get("server"), "username": _agreement_context.get("fields", {}).get("username")
		}
	)
	context["purpose"] = _agreement_context.get("operation", "register")
	interaction_requested.emit(kind, context)


func _sign_and_login_async(context: Dictionary, version: String) -> Dictionary:
	var generation := _generation
	var credential: Dictionary = context.get("fields", {}).duplicate(true)
	credential["kind"] = "auto_login" if context.get("operation") == "auto_login" else "password"
	var response: Dictionary = await _api.accept_agreement_async(context.get("server"), version, credential)
	if generation != _generation or not is_inside_tree():
		return _result(false, CODE_CANCELLED)
	if not response.get("ok"):
		return response
	return await _api.request_async(context.get("operation"), context.get("server"), context.get("fields", {}))


func _end_active_session() -> void:
	cancel()
	_session.clear()


func _forget_options(server: String, username: String) -> Error:
	var removed := _storage.forget_login_token(server, username) if not username.is_empty() else OK
	var profile := _profile.duplicate(true)
	var index := _find_account_index(profile.get("accounts", []), server, username)
	if index >= 0:
		profile["accounts"][index]["remember"] = false
		profile["accounts"][index]["auto_login"] = false
	var saved := _persist(profile)
	_disable_memory(server, username)
	return removed if removed != OK else saved


func _disable_memory(server: String, username: String) -> void:
	var index := _find_account_index(_profile.get("accounts", []), server, username)
	if index >= 0:
		_profile["accounts"][index]["remember"] = false
		_profile["accounts"][index]["auto_login"] = false


func _find_entry(server: String, username: String) -> Dictionary:
	var index := _find_account_index(_profile.get("accounts", []), server, username)
	return {} if index < 0 else _profile.get("accounts", [])[index]


func _find_account_index(accounts: Array, server: String, username: String) -> int:
	for index in accounts.size():
		if accounts[index].get("server") == server and accounts[index].get("username") == username:
			return index
	return -1


func _persist(profile: Dictionary) -> Error:
	if not _is_storage_ready:
		return ERR_INVALID_DATA
	var result := _storage.write_login_profile(profile)
	_has_storage_error = result != OK
	if result == OK:
		_profile = profile
	return result


func _emit(code: String, has_storage_error: bool = false, detail: String = "") -> void:
	if _is_exiting:
		return
	_has_storage_error = has_storage_error or not _is_storage_ready
	account_state_changed.emit(
		{
			"phase":
			(
				AccountPhase.BUSY
				if _is_busy
				else (AccountPhase.SIGNED_IN if not _session.is_empty() else AccountPhase.SIGNED_OUT)
			),
			"code": code,
			"storage_error": _has_storage_error,
			"detail": detail
		}
	)


func _result(ok: bool, code: String, has_storage_error: bool = false) -> Dictionary:
	return {"ok": ok, "code": code, "storage_error": has_storage_error}


func _log_security(
	action: String, outcome: String, code: String, server: String, username: String, detail: String = ""
) -> void:
	LogEvents.record_auth_event(_logger, action, outcome, code, ServerAddress.normalize(server), username, detail)


func _migrate_profile(data: Dictionary, server: String) -> void:
	var migrated := {
		"version": PROFILE_VERSION,
		"server": Defaults.get_default_server() if server.is_empty() else server,
		"username": data.get("username"),
		"accounts": [],
	}
	if not data.get("username").is_empty():
		var should_remember: bool = data.get("remember") and not server.is_empty()
		migrated.get("accounts", []).append(
			{
				"server": migrated.get("server"),
				"username": data.get("username"),
				"remember": should_remember,
				"auto_login": should_remember,
				"last_used": 0
			}
		)
	_profile = migrated
	_has_storage_error = _storage.write_login_profile(migrated) != OK
	_is_storage_ready = not _has_storage_error


func _parse_profile_accounts(entries: Array) -> Dictionary:
	var accounts: Array[Dictionary] = []
	var keys: Dictionary[String, bool] = {}
	for value: Variant in entries:
		if not _valid_account_entry(value):
			return {"ok": false, "accounts": [], "code": CODE_INVALID_CONFIG}
		var entry: Dictionary = value
		var address := ServerAddress.normalize(str(entry.get("server", "")))
		var username: String = entry.get("username", "")
		var key := AccountScope.compute_key(address, username)
		if (
			address.is_empty()
			or username.is_empty()
			or keys.has(key)
			or not is_finite(float(entry.get("last_used", 0)))
		):
			return {"ok": false, "accounts": [], "code": CODE_INVALID_CONFIG}
		keys[key] = true
		(
			accounts
			. append(
				{
					"server": address,
					"username": username,
					"remember": entry.get("remember", false),
					"auto_login": entry.get("auto_login", false) and entry.get("remember", false),
					"last_used": entry.get("last_used", 0),
				}
			)
		)
	return {"ok": true, "accounts": accounts, "code": CODE_OK}


func _valid_account_entry(entry: Variant) -> bool:
	if not entry is Dictionary or not entry.get("server") is String or not entry.get("username") is String:
		return false
	return (
		entry.get("remember") is bool
		and entry.get("auto_login") is bool
		and (entry.get("last_used") is int or entry.get("last_used") is float)
	)


func _accept_account(
	operation: String,
	server: String,
	fields: Dictionary,
	should_remember: bool,
	should_auto_login: bool,
	response: Dictionary
) -> void:
	var address := ServerAddress.normalize(server)
	var username: String = fields.get("username", fields.get("new_username", ""))
	var profile := _profile.duplicate(true)
	profile["server"] = address
	profile["username"] = username
	if operation in ["login", "auto_login"]:
		_accept_login(profile, address, username, should_remember, should_auto_login, response)
	if _persist(profile) != OK:
		response["storage_error"] = true
	if response.get("storage_error") and operation in ["login", "auto_login"]:
		var forget_err := _storage.forget_login_token(address, username)
		if forget_err != OK:
			_logger.record_as(
				"business",
				"account_state",
				{
					"phase": "cleanup",
					"code": CODE_STORAGE_ERROR,
					"detail": "forget_login_token failed: %s" % error_string(forget_err),
					"level": ModuleLogger.LEVEL_WARN
				}
			)
		_disable_memory(address, username)


func _accept_login(
	profile: Dictionary,
	address: String,
	username: String,
	should_remember: bool,
	should_auto_login: bool,
	response: Dictionary
) -> void:
	_session = response.get("data", {}).duplicate(true)
	_session["server"] = address
	_session["username"] = username
	var stored := ERR_UNAVAILABLE
	if _is_storage_ready:
		stored = (
			_storage.save_login_token(address, username, _session.get("login_token"))
			if should_remember
			else _storage.forget_login_token(address, username)
		)
	response["storage_error"] = stored != OK or response.get("storage_error", false)
	if _registration.settle_login(address, username) != OK:
		response["storage_error"] = true
	var index := _find_account_index(profile.get("accounts", []), address, username)
	if index >= 0:
		profile.get("accounts", []).remove_at(index)
	profile.get("accounts", []).push_front(
		{
			"server": address,
			"username": username,
			"remember": should_remember and stored == OK,
			"auto_login": should_auto_login and stored == OK,
			"last_used": Time.get_unix_time_from_system()
		}
	)


func _valid_profile_shape(data: Dictionary, server: String) -> bool:
	return data.get("version") == PROFILE_VERSION and not server.is_empty() and data.get("accounts") is Array
