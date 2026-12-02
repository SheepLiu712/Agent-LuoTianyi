extends Node
## 只协调账号弹窗；凭据和恢复判断由 session 持有，UI 从不落盘。
const AGREEMENT_DIALOG_SCENE = preload("res://scenes/ui/windows/agreement_dialog.tscn")
const DECISION_DIALOG_SCENE = preload("res://scenes/ui/components/decision_dialog.tscn")
signal completed(operation: String, response: Dictionary)
signal login_confirmation(username: String)
signal exit_requested
var _session: Node
var _host: Control
var _dialog: Window
var _decision: Window
var _context: Dictionary = {}

func setup(host: Control, session: Node) -> void:
	_host = host
	_session = session
	session.interaction_requested.connect(_interaction)

func _interaction(kind: String, context: Dictionary) -> void:
	_context = context.duplicate(true)
	if kind == "agreement": _open_agreement()
	elif kind == "resume": _offer_resume()
	elif kind == "login_confirmation": _offer_login()

func _open_agreement() -> void:
	if is_instance_valid(_dialog): return
	_dialog = AGREEMENT_DIALOG_SCENE.instantiate()
	var server := str(_context.server)
	_dialog.setup(func(): return await _session.fetch_agreement(server), true)
	var host_style: Variant = _host.get("_ui_style") if _host != null else null
	if host_style != null and _dialog.has_method("set_ui_style"):
		_dialog.set_ui_style(host_style)
	_dialog.set_reject_text("不同意，返回注册" if _context.get("purpose", "register") == "register" else "不同意并退出")
	_host.add_child(_dialog)
	_dialog.submit_requested.connect(_submit)
	_dialog.closed.connect(_closed)
	_dialog.open()

func _submit(version: String) -> void:
	var dialog := _dialog
	var response: Dictionary = await _session.complete_agreement(version)
	if not is_instance_valid(dialog) or dialog != _dialog: return
	if response.ok:
		var operation := "register" if _context.purpose == "register" else "login"
		dialog.finish_submit(true)
		completed.emit(operation, response)
		return
	_handle_failure(response)

func _handle_failure(response: Dictionary) -> void:
	_dialog.finish_submit(false, _failure_text(response))
	if response.code in ["AGREEMENT_CHANGED", "AGREEMENT_REQUIRED"]:
		_context = _session.registration_context() if _context.purpose == "register" else _context
		_context.purpose = "register" if _context.has("registration_request_id") else _context.get("purpose", "login")
		_dialog.reload_document("用户协议已更新，请重新阅读；阅读要求已重置。")
	elif response.code == "REGISTRATION_REQUEST_CONFLICT":
		_offer_conflict()
	elif response.code == "REGISTRATION_LOGIN_REQUIRED":
		_dialog.request_close()
		_offer_login()
	elif int(response.get("status", 0)) == 401:
		_dialog.request_close()
		login_confirmation.emit(str(_context.get("username", "")))
		completed.emit("login", response)
	elif response.get("close_flow", false):
		_dialog.request_close()
		completed.emit("register", response)

static func _failure_text(response: Dictionary) -> String:
	var messages := {
		"REGISTRATION_RESULT_UNKNOWN":"无法确认上次注册是否成功。请使用原用户名、密码和邀请码重试，或先尝试登录确认。",
		"REGISTRATION_REQUEST_CONFLICT":"注册请求与原记录不一致。请核验原用户名、密码和邀请码，或先登录确认。",
		"REGISTRATION_LOGIN_REQUIRED":"原注册结果无法核验，请使用同一用户名和密码登录确认。",
		"STORAGE_ERROR":"无法保存注册恢复记录，已停止提交。请检查本地存储后重试。"}
	return messages.get(response.code, "提交未能完成，请检查网络后重试。")

func _closed(accepted: bool) -> void:
	var dialog := _dialog
	var user_closed: bool = is_instance_valid(dialog) and dialog.user_closed
	var purpose := str(_context.get("purpose", "register"))
	_dialog = null
	if is_instance_valid(dialog): dialog.queue_free()
	if is_instance_valid(_decision):
		_decision.hide()
		_decision.queue_free()
		_decision = null
	_session.cancel_agreement_document()
	if not accepted:
		_session.cancel_agreement()
		if user_closed and purpose != "register": exit_requested.emit()

func _decision_window(title_text: String, message: String, confirm: String, cancel_flow: bool = true) -> Window:
	if is_instance_valid(_decision): _decision.queue_free()
	_decision = DECISION_DIALOG_SCENE.instantiate()
	_decision.title = title_text
	_decision.dialog_text = message
	_decision.ok_button_text = confirm
	_decision.cancel_button_text = "保留记录，稍后确认"
	_host.add_child(_decision)
	if cancel_flow: _decision.canceled.connect(func(): _session.cancel_agreement())
	return _decision

func _offer_resume() -> void:
	var message := "上次注册结果尚未确认。请确保填写的是原用户名、密码和邀请码；继续将核验同一请求，不会自动创建新请求。"
	if _context.get("mode") == "legacy":
		message = "无法确认上次注册是否成功。请使用原用户名、密码和邀请码重试，或先尝试登录确认；请勿修改原注册信息后重新提交。"
	var decision := _decision_window("继续上次注册", message, "使用原信息继续核验")
	decision.confirmed.connect(_resume_registration)
	decision.popup_centered()

func _resume_registration() -> void:
	var response: Dictionary = await _session.resume_registration()
	if not response.get("interaction", false): completed.emit("register", response)

func _offer_login() -> void:
	var username := str(_context.get("username", ""))
	var decision := _decision_window("请先登录确认", "原注册结果无法核验，请使用同一用户名和密码登录确认。待确认记录会一直保留，登录其他账号不会清除它。", "返回登录确认")
	decision.confirmed.connect(func():
		_session.cancel_agreement()
		login_confirmation.emit(username))
	decision.popup_centered()

func _offer_conflict() -> void:
	var dialog := _dialog
	var request_id := str(_session.registration_context().get("registration_request_id", ""))
	var decision := _decision_window("确认放弃本地恢复", "该请求与服务端记录不一致。建议先核验原信息或登录确认。清除本地记录不代表旧注册失败，不会撤销账号，也不会退还邀请码。确认放弃后需重新阅读协议。", "确认放弃本地恢复", false)
	decision.destructive_action = true
	# 保留冲突记录时仍停留在签署窗口，允许用同一请求再次核验。
	decision.confirmed.connect(func():
		if not is_instance_valid(dialog) or dialog != _dialog: return
		var response: Dictionary = _session.discard_registration(request_id)
		if response.ok: dialog.request_close()
		else: dialog.finish_submit(false, _failure_text(response)))
	decision.popup_centered()
