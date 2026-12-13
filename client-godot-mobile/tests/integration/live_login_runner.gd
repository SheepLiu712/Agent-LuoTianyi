extends SceneTree
## Bounded live login contract for the Godot mobile chat.v1 client.
##
## ``scripts/mock_chat_server.py`` serves the synthetic key and login endpoints
## on loopback. The runner drives the production HttpClient + AccountApi. The
## OAEP ciphertext is produced by the Python test with the mock's own public
## key and injected through a test encryptor, so the mock decrypts the same
## bytes the Android client will send; no plaintext password is transmitted.
##
## Covered:
##
## * public key fetch + OAEP login through the real HTTP stack;
## * login ``user_id`` is the account name while history carries a UUID;
## * a wrong ciphertext maps to ``AUTH_REJECTED`` with status 401.
##
## Run through ``tests/integration/test_live_mock.py``; it sets MOCK_CHAT_*.

const HttpClient = preload("res://src/network/http_client.gd")
const AccountApi = preload("res://src/account/account_api.gd")
const AccountSession = preload("res://src/account/account_session.gd")

const TOTAL_TIMEOUT_MS := 60000

var _address := ""
var _username := ""
var _ciphertext := PackedByteArray()
var _bad_ciphertext := PackedByteArray()
var _character := ""
var _history_user_id := ""
var _login_data := {}
var _checks := 0
var _failures: Array[String] = []
var _started := false
var _finished := false
var _started_at_ms := 0


class InjectedEncryptor:
	extends RefCounted

	var ciphertexts: Array[PackedByteArray] = []
	var calls := 0
	var last_pem := ""

	func encrypt_password(pem: String, _password: String) -> Dictionary:
		calls += 1
		last_pem = pem
		if calls > ciphertexts.size():
			return {"ok": false, "code": "ENCRYPTION_ERROR", "detail": "no ciphertext", "data": PackedByteArray()}
		return {"ok": true, "code": "", "detail": "", "data": ciphertexts[calls - 1]}


func _process(_delta: float) -> bool:
	if not _started:
		_started = true
		_started_at_ms = Time.get_ticks_msec()
		_run()
	elif not _finished and Time.get_ticks_msec() - _started_at_ms > TOTAL_TIMEOUT_MS:
		_fail("登录集成总超时")
		_finish()
	return false


func _run() -> void:
	_read_environment()
	if _address.is_empty() or _username.is_empty() or _ciphertext.is_empty():
		_fail("缺少 MOCK_CHAT_* 环境变量")
		_finish()
		return
	print("LIVE_LOGIN STEP login")
	await _run_login()
	if not _failures.is_empty():
		_finish()
		return
	print("LIVE_LOGIN STEP identity")
	_run_identity()
	_finish()


func _read_environment() -> void:
	_address = OS.get_environment("MOCK_CHAT_ADDRESS").strip_edges()
	_username = OS.get_environment("MOCK_CHAT_USERNAME").strip_edges()
	_ciphertext = Marshalls.base64_to_raw(OS.get_environment("MOCK_CHAT_CIPHERTEXT"))
	_bad_ciphertext = Marshalls.base64_to_raw(OS.get_environment("MOCK_CHAT_BAD_CIPHERTEXT"))
	_character = OS.get_environment("MOCK_CHAT_CHARACTER").strip_edges()
	_history_user_id = OS.get_environment("MOCK_CHAT_HISTORY_USER_ID").strip_edges()


func _run_login() -> void:
	var http := HttpClient.new()
	root.add_child(http)
	var encryptor := InjectedEncryptor.new()
	encryptor.ciphertexts = [_ciphertext, _bad_ciphertext]
	var account_api := AccountApi.new()
	account_api.setup(http, encryptor)
	root.add_child(account_api)

	var login: Dictionary = await account_api.login(_address, _username, "unused-plaintext")
	_check(bool(login.get("ok", false)), "OAEP 登录成功：%s" % str(login.get("detail", "")))
	var data: Dictionary = login.get("data", {})
	_login_data = data
	_check(str(data.get("user_id", "")) == _username, "登录 user_id 是账号名")
	_check(not str(data.get("login_token", "")).is_empty(), "登录返回 login_token")
	_check(not str(data.get("message_token", "")).is_empty(), "登录返回 message_token")
	_check(
		str(data.get("login_token", "")) != str(data.get("message_token", "")),
		"login_token 与 message_token 不同"
	)
	_check(encryptor.calls == 1, "密码加密恰好一次")
	_check(encryptor.last_pem.contains("BEGIN PUBLIC KEY"), "加密器收到服务器公钥 PEM")
	_check(not encryptor.last_pem.is_empty(), "公钥通过真实 HTTP 拉取")

	var rejected: Dictionary = await account_api.login(_address, _username, "unused-plaintext")
	_check(not bool(rejected.get("ok", false)), "错误密文登录被拒绝")
	_check(str(rejected.get("code", "")) == "AUTH_REJECTED", "错误密文映射为 AUTH_REJECTED")
	_check(int(rejected.get("status", 0)) == 401, "错误密文返回 401")
	_check(encryptor.calls == 2, "第二次加密请求也经过加密器")
	_cleanup_nodes([http, account_api])


func _run_identity() -> void:
	var session := AccountSession.new()
	_check(
		session.apply_login(
			_address,
			_username,
			{
				"user_id": _username,
				"login_token": str(_login_data.get("login_token", "")),
				"message_token": str(_login_data.get("message_token", "")),
			}
		),
		"登录会话初始化"
	)
	_check(session.user_id == _username, "登录阶段 user_id 是账号名")
	_check(not _history_user_id.is_empty(), "测试注入了 history UUID")
	_check(_history_user_id != _username, "history UUID 与账号名不同")
	_check(session.adopt_history_identity(_history_user_id), "会话采纳 history UUID")
	_check(session.user_id == _history_user_id, "采纳后会话 user_id 是 UUID")
	session.set_character(_character)
	_check(
		session.identity_key() == "%s|%s|%s" % [_address, _history_user_id, _character],
		"身份键绑定服务器 + UUID + 角色"
	)


func _check(condition: bool, message: String) -> bool:
	_checks += 1
	if not condition:
		_failures.append(message)
	return condition


func _fail(message: String) -> void:
	_check(false, message)


func _cleanup_nodes(nodes: Array) -> void:
	for node in nodes:
		if is_instance_valid(node):
			node.queue_free()


func _finish() -> void:
	if _finished:
		return
	_finished = true
	if _failures.is_empty():
		print("LIVE_LOGIN PASS (%d checks)" % _checks)
		quit(0)
		return
	for failure in _failures:
		print("LIVE_LOGIN FAIL: %s" % failure)
	print("LIVE_LOGIN FAILED (%d checks, %d failures)" % [_checks, _failures.size()])
	quit(1)
