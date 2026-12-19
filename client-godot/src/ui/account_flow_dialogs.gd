extends Node
## 只协调账号弹窗；凭据和恢复判断由 session 持有，UI 从不落盘。

signal operation_completed(operation: String, response: Dictionary)
signal login_confirmation_requested(username: String)
signal exit_requested

const AccountSession = preload("res://src/session/account_session.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const AgreementDialog = preload("res://src/ui/agreement_dialog.gd")
const DecisionDialog = preload("res://src/ui/decision_dialog.gd")
const AGREEMENT_DIALOG_SCENE = preload("res://scenes/ui/windows/agreement_dialog.tscn")
const DECISION_DIALOG_SCENE = preload("res://scenes/ui/components/decision_dialog.tscn")

const INTERACTION_AGREEMENT := "agreement"
const INTERACTION_RESUME := "resume"
const INTERACTION_LOGIN_CONFIRMATION := "login_confirmation"
const PURPOSE_REGISTER := "register"
const PURPOSE_LOGIN := "login"
const PURPOSE_AUTO_LOGIN := "auto_login"
const MODE_LEGACY := "legacy"
const CODE_AGREEMENT_CHANGED := "AGREEMENT_CHANGED"
const CODE_AGREEMENT_REQUIRED := "AGREEMENT_REQUIRED"
const CODE_REGISTRATION_REQUEST_CONFLICT := "REGISTRATION_REQUEST_CONFLICT"
const CODE_REGISTRATION_LOGIN_REQUIRED := "REGISTRATION_LOGIN_REQUIRED"
const HTTP_UNAUTHORIZED := 401
const DEFAULT_FAILURE_TEXT := "提交未能完成，请检查网络后重试。"

var _session: AccountSession
var _host: Control
var _ui_style: UiStyleController
var _error_text: Callable
var _dialog: AgreementDialog
var _decision: DecisionDialog
var _context: Dictionary = {}


func setup(host: Control, session: AccountSession, ui_style: UiStyleController, error_text: Callable) -> void:
	_host = host
	_session = session
	_ui_style = ui_style
	_error_text = error_text
	if not _session.interaction_requested.is_connected(_on_session_interaction_requested):
		_session.interaction_requested.connect(_on_session_interaction_requested)
	if is_instance_valid(_dialog) and _ui_style != null:
		_dialog.set_ui_style(_ui_style)


func dispose() -> void:
	if is_instance_valid(_session):
		if _session.interaction_requested.is_connected(_on_session_interaction_requested):
			_session.interaction_requested.disconnect(_on_session_interaction_requested)
		_session.cancel_agreement_document()
		_session.cancel_agreement()
	if is_instance_valid(_dialog):
		if _dialog.closed.is_connected(_on_agreement_closed):
			_dialog.closed.disconnect(_on_agreement_closed)
		if _dialog.submit_requested.is_connected(_on_agreement_submit_requested_async):
			_dialog.submit_requested.disconnect(_on_agreement_submit_requested_async)
		_dialog.hide()
		_dialog.queue_free()
	if is_instance_valid(_decision):
		_decision.hide()
		_decision.queue_free()
	_dialog = null
	_decision = null
	_session = null
	_host = null
	_error_text = Callable()


func _on_session_interaction_requested(kind: String, context: Dictionary) -> void:
	_context = context.duplicate(true)
	match kind:
		INTERACTION_AGREEMENT:
			_open_agreement()
		INTERACTION_RESUME:
			_offer_resume()
		INTERACTION_LOGIN_CONFIRMATION:
			_offer_login()


func _open_agreement() -> void:
	if is_instance_valid(_dialog):
		return
	_dialog = AGREEMENT_DIALOG_SCENE.instantiate() as AgreementDialog
	var server := str(_context.get("server", ""))
	_dialog.setup(_load_agreement_async.bind(server), true)
	if _ui_style != null:
		_dialog.set_ui_style(_ui_style)
	var purpose := str(_context.get("purpose", PURPOSE_REGISTER))
	var reject_text := "不同意，返回注册" if purpose == PURPOSE_REGISTER else "不同意并退出"
	_dialog.set_reject_text(reject_text)
	_host.add_child(_dialog)
	_dialog.submit_requested.connect(_on_agreement_submit_requested_async)
	_dialog.closed.connect(_on_agreement_closed)
	_dialog.open()


func _on_agreement_submit_requested_async(version: String) -> void:
	var dialog := _dialog
	var session := _session
	var response: Dictionary = await session.complete_agreement_async(version)
	if not _is_current_dialog(dialog, session):
		return
	if bool(response.get("ok", false)):
		var operation := (
			PURPOSE_REGISTER
			if str(_context.get("purpose", PURPOSE_LOGIN)) == PURPOSE_REGISTER
			else PURPOSE_LOGIN
		)
		dialog.finish_submit(true)
		operation_completed.emit(operation, response)
		return
	_handle_failure(response)


func _handle_failure(response: Dictionary) -> void:
	if not is_instance_valid(_dialog):
		return
	var purpose := str(_context.get("purpose", PURPOSE_LOGIN))
	var code := str(response.get("code", ""))
	_dialog.finish_submit(false, _get_failure_text(response))
	if code in [CODE_AGREEMENT_CHANGED, CODE_AGREEMENT_REQUIRED]:
		if purpose == PURPOSE_REGISTER:
			var context := _session.get_registration_context()
			context["purpose"] = purpose
			_context = context
		_dialog.reload_document_async("用户协议已更新，请重新阅读；阅读要求已重置。")
	elif code == CODE_REGISTRATION_REQUEST_CONFLICT:
		_offer_conflict()
	elif code == CODE_REGISTRATION_LOGIN_REQUIRED:
		_dialog.request_close()
		_offer_login()
	elif int(response.get("status", 0)) == HTTP_UNAUTHORIZED:
		_dialog.request_close()
		login_confirmation_requested.emit(str(_context.get("username", "")))
		operation_completed.emit(PURPOSE_LOGIN, response)
	elif bool(response.get("close_flow", false)):
		_dialog.request_close()
		operation_completed.emit(PURPOSE_REGISTER, response)


func _get_failure_text(response: Dictionary) -> String:
	if _error_text.is_valid():
		return str(_error_text.call(str(response.get("code", ""))))
	return DEFAULT_FAILURE_TEXT


func _on_agreement_closed(is_accepted: bool) -> void:
	var dialog := _dialog
	var is_user_closed := is_instance_valid(dialog) and dialog.is_user_closed
	var purpose := str(_context.get("purpose", PURPOSE_REGISTER))
	_dialog = null
	if is_instance_valid(dialog):
		dialog.queue_free()
	if is_instance_valid(_decision):
		_decision.hide()
		_decision.queue_free()
		_decision = null
	_session.cancel_agreement_document()
	if not is_accepted:
		_session.cancel_agreement()
		if is_user_closed and purpose in [PURPOSE_LOGIN, PURPOSE_AUTO_LOGIN]:
			exit_requested.emit()


func _decision_window(
	title_text: String, message: String, confirm_text: String, should_cancel_flow: bool = true
) -> DecisionDialog:
	if is_instance_valid(_decision):
		_decision.hide()
		_decision.queue_free()
	_decision = DECISION_DIALOG_SCENE.instantiate() as DecisionDialog
	_decision.title = title_text
	_decision.dialog_text = message
	_decision.ok_button_text = confirm_text
	_decision.cancel_button_text = "保留记录，稍后确认"
	_host.add_child(_decision)
	if should_cancel_flow:
		_decision.canceled.connect(_on_decision_canceled)
	return _decision


func _on_decision_canceled() -> void:
	_session.cancel_agreement()


func _offer_resume() -> void:
	var message := "上次注册结果尚未确认。请确保填写的是原用户名、密码和邀请码；继续将核验同一请求，不会自动创建新请求。"
	if str(_context.get("mode", "")) == MODE_LEGACY:
		message = "无法确认上次注册是否成功。请使用原用户名、密码和邀请码重试，或先尝试登录确认；请勿修改原注册信息后重新提交。"
	var decision := _decision_window("继续上次注册", message, "使用原信息继续核验")
	decision.confirmed.connect(_on_resume_confirmed_async)
	decision.popup_centered()


func _on_resume_confirmed_async() -> void:
	var session := _session
	var response: Dictionary = await session.resume_registration_async()
	if not _is_current_session(session):
		return
	if not bool(response.get("interaction", false)):
		operation_completed.emit(PURPOSE_REGISTER, response)


func _offer_login() -> void:
	var username := str(_context.get("username", ""))
	var decision := _decision_window(
		"请先登录确认",
		"原注册结果无法核验，请使用同一用户名和密码登录确认。待确认记录会一直保留，登录其他账号不会清除它。",
		"返回登录确认"
	)
	decision.confirmed.connect(_on_login_confirmation_confirmed.bind(username))
	decision.popup_centered()


func _on_login_confirmation_confirmed(username: String) -> void:
	_session.cancel_agreement()
	login_confirmation_requested.emit(username)


func _offer_conflict() -> void:
	var dialog := _dialog
	var request_id := str(_session.get_registration_context().get("registration_request_id", ""))
	var decision := _decision_window(
		"确认放弃本地恢复",
		"该请求与服务端记录不一致。建议先核验原信息或登录确认。清除本地记录不代表旧注册失败，不会撤销账号，也不会退还邀请码。确认放弃后需重新阅读协议。",
		"确认放弃本地恢复",
		false
	)
	decision.is_destructive = true
	decision.confirmed.connect(_on_conflict_discard_confirmed.bind(dialog, request_id))
	decision.popup_centered()


func _on_conflict_discard_confirmed(dialog: AgreementDialog, request_id: String) -> void:
	if not is_instance_valid(dialog) or dialog != _dialog or not _is_current_session(_session):
		return
	var response := _session.discard_registration(request_id)
	if bool(response.get("ok", false)):
		dialog.request_close()
	else:
		dialog.finish_submit(false, _get_failure_text(response))


func _load_agreement_async(server: String) -> Dictionary:
	var session := _session
	var response: Dictionary = await session.fetch_agreement_async(server)
	if not _is_current_session(session):
		return {}
	return response


func _is_current_dialog(dialog: AgreementDialog, session: AccountSession) -> bool:
	return (
		is_inside_tree()
		and not is_queued_for_deletion()
		and is_instance_valid(dialog)
		and dialog == _dialog
		and _is_current_session(session)
	)


func _is_current_session(session: AccountSession) -> bool:
	return (
		is_inside_tree()
		and not is_queued_for_deletion()
		and is_instance_valid(session)
		and session == _session
	)
