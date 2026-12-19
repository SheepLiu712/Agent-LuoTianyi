extends PanelContainer
signal log_requested
signal feedback_requested
signal exit_requested

enum Mode { LOGIN, REGISTER, RESET }

const Session = preload("res://src/session/account_session.gd")
const PopupToggle = preload("res://src/ui/popup_toggle.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const InputService = preload("res://src/platform/input_service.gd")
const AccountFlowDialogs = preload("res://src/ui/account_flow_dialogs.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const HISTORY_ROW_SCENE = preload("res://scenes/ui/components/login_account_row.tscn")
const LoginAccountRow = preload("res://src/ui/login_account_row.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const LoginStyle = preload("res://src/ui/login_style.gd")
const ModalExclusivePolicy = preload("res://src/ui/modal_exclusive_policy.gd")
const ModalWindowLayout = preload("res://src/ui/modal_window_layout.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const EYE_ICON := preload("res://assets/ui/icons/ui_eye.svg")
const EYE_OFF_ICON := preload("res://assets/ui/icons/ui_eye_off.svg")
const ERROR_MESSAGES: Dictionary[String, String] = {
	"OK": "登录成功。",
	"LOGGED_OUT": "",
	"PENDING": "正在处理…",
	"CANCELLED": "请求已取消。",
	"REGISTRATION_RESULT_UNKNOWN": "无法确认上次注册是否成功。请使用原用户名、密码和邀请码重试，或先尝试登录确认。",
	"REGISTRATION_REQUEST_CONFLICT": "注册请求与原记录不一致。请核验原用户名、密码和邀请码，或先登录确认。",
	"REGISTRATION_LOGIN_REQUIRED": "原注册结果无法核验，请使用同一用户名和密码登录确认。",
	"REGISTRATION_INPUT_CHANGED": "上次注册结果尚未确认，请先使用原用户名、密码和邀请码核验，不能修改后新建请求。",
	"PASSWORD_DECRYPT_FAILED": "服务端无法解密密码，请稍后重试；待确认注册记录仍保留。",
	"AGREEMENT_CHANGED": "用户协议已更新，请重新阅读。",
	"INVALID_AGREEMENT_INPUT": "协议提交字段不合法，请重新打开协议后重试。",
	"AUTH_REJECTED": "用户名或密码错误，或已保存的登录信息已失效。",
	"INVALID_INPUT": "请填写完整信息并检查服务器地址。",
	"TIMEOUT": "连接超时，请稍后重试。",
	"NETWORK_ERROR": "无法连接服务器，请检查地址和网络。",
	"PUBLIC_KEY_ERROR": "无法连接服务器，请检查网络或服务器地址。",
	"ENCRYPTION_ERROR": "登录暂时无法完成，请稍后重试。",
	"INVALID_RESPONSE": "服务器响应异常，请稍后重试。",
	"CREDENTIAL_UNAVAILABLE": "无法读取已保存的登录信息，请重新登录。",
	"HTTP_ERROR": "服务器暂时无法处理，请稍后重试。",
	"NO_SAVED_LOGIN": "请使用密码登录。",
	"SERVER_CHANGED": "服务器已更新。",
	"CHECKING_SERVER": "正在验证服务器…",
	"INSECURE_SERVER": "该地址未启用 HTTPS，已拒绝发送账号信息。",
	"ACCOUNT_SELECTED": "",
	"ACCOUNT_REMOVED": "本机账号记录已移除。",
	"OPTIONS_CHANGED": "",
	"STORAGE_ERROR": "无法保存本机账号或注册恢复记录，操作已停止。请检查本地存储后重试。",
	"BUSY": "正在处理中，请稍候。",
}
const OPERATION_LOGIN := "login"
const OPERATION_REGISTER := "register"
const OPERATION_RESET := "reset"
const OPERATION_BY_MODE: Dictionary[int, String] = {
	Mode.LOGIN: OPERATION_LOGIN,
	Mode.REGISTER: OPERATION_REGISTER,
	Mode.RESET: OPERATION_RESET,
}
const ERROR_CODES: Array[String] = [
	"AUTH_REJECTED",
	"INVALID_INPUT",
	"INSECURE_SERVER",
	"TIMEOUT",
	"NETWORK_ERROR",
	"PUBLIC_KEY_ERROR",
	"ENCRYPTION_ERROR",
	"INVALID_RESPONSE",
	"CREDENTIAL_UNAVAILABLE",
	"HTTP_ERROR",
	"NO_SAVED_LOGIN",
	"BUSY",
]
const PROBE_STAGE_LABELS: Dictionary[String, String] = {
	"HTTP": "正常",
	"DNS": "DNS 解析失败",
	"TCP": "连接失败",
	"TLS": "TLS 证书校验失败",
	"TIMEOUT": "连接超时",
	"CANCELLED": "已取消",
	"SKIPPED": "已跳过",
	"INSECURE": "必须使用 HTTPS",
}
const LOGIN_TOP_SPACER_HEIGHT := 52.0
const OTHER_TOP_SPACER_HEIGHT := 12.0
const THEME_SWITCH_COOLDOWN_MSEC := 500
const COMPACT_FORM_WIDTH := 440.0
const MENU_POPUP_RIGHT_OFFSET := 192.0
const MENU_POPUP_SIZE := Vector2i(168, 152)
const POPUP_EDGE_PADDING := 8.0
const POPUP_MAX_SIZE_PADDING := 16
const MENU_POPUP_VERTICAL_GAP := 6.0
const HISTORY_POPUP_MAX_HEIGHT := 280
const HISTORY_POPUP_MIN_HEIGHT := 64
const HISTORY_ROW_HEIGHT := 48
const HISTORY_POPUP_VERTICAL_PADDING := 16
const HISTORY_POPUP_GAP := 6.0
const SERVER_DIALOG_PRESENT_OFFSET := 260
const SERVER_DIALOG_SIZE := Vector2i(416, 300)
const ACCOUNT_SELECTION_CODES: Array[String] = [
	Session.CODE_SERVER_CHANGED,
	Session.CODE_ACCOUNT_SELECTED,
	Session.CODE_ACCOUNT_REMOVED,
	Session.CODE_LOGGED_OUT,
]
const INTERACTION_REQUIRED_CODES: Array[String] = [
	Session.CODE_AGREEMENT_REQUIRED,
	Session.CODE_REGISTRATION_RESUME_REQUIRED,
	Session.CODE_REGISTRATION_LOGIN_REQUIRED,
]
const AUTO_PROBE_ERROR_CODES: Array[String] = ["NETWORK_ERROR", "TIMEOUT", "PUBLIC_KEY_ERROR"]
const IDLE_SUBMIT_TEXTS: Dictionary[int, String] = {
	Mode.LOGIN: "登录",
	Mode.REGISTER: "注册",
	Mode.RESET: "重置账号",
}
const BUSY_SUBMIT_TEXTS: Dictionary[int, String] = {
	Mode.LOGIN: "登录中",
	Mode.REGISTER: "注册中",
	Mode.RESET: "重置中",
}

@export var input_service: InputService = InputService.new()
var _session: Session
var _fields: Dictionary[String, LineEdit] = {}
var _is_initialized := false
var _session_generation := 0
var _mode: Mode = Mode.LOGIN
var _is_busy := false
var _is_checking_server := false
var _is_probing := false
var _is_syncing := false
var _uses_manual_password := false
var _removing := ""
var _menu_trigger: PopupToggle
var _history_trigger: PopupToggle
var _ui_style: UiStyleController
var _log: ModuleLogger
var _flow_dialogs: AccountFlowDialogs
var _ime_controller: InputService.ImeController
var _is_ime_locked := false
var _theme_switch_cooldown_until_msec := 0
@onready var _form: VBoxContainer = %Form
@onready var _remember: CheckBox = %Remember
@onready var _automatic: CheckBox = %AutoLogin
@onready var _submit: Button = %Submit
@onready var _status: Label = %Status
@onready var _log_unread: Control = %LogUnread
@onready var _avatar_frame: Control = %AvatarFrame


func _ready() -> void:
	_apply_login_style()
	_menu_trigger = PopupToggle.new(%MenuButton, %MenuPopup)
	_history_trigger = PopupToggle.new(%HistoryButton, %HistoryPopup)
	_initialize()
	_bind_session()


func _exit_tree() -> void:
	request_ready()
	_disconnect_ui_style(_ui_style)
	_session_generation += 1
	if is_instance_valid(_session) and _session.account_state_changed.is_connected(_on_session_account_state_changed):
		_session.account_state_changed.disconnect(_on_session_account_state_changed)
	_dispose_flow_dialogs()
	if _menu_trigger != null:
		_menu_trigger.dispose()
	if _history_trigger != null:
		_history_trigger.dispose()
	_set_password_ime_locked(false)


# Tab 由登录表单优先接管：发布版里依赖 focus_next 时仍可能被窗口的
# 空间导航带到右侧历史账号按钮，这里直接计算并抓取目标焦点。
func _input(event: InputEvent) -> void:
	if not is_visible_in_tree():
		return
	if not event is InputEventKey or not event.pressed or event.echo:
		return
	if event.keycode != KEY_TAB and event.physical_keycode != KEY_TAB:
		return
	var order := _focus_order()
	if order.size() < 2:
		return
	var focused := get_viewport().gui_get_focus_owner()
	var index := order.find(focused)
	if index == -1:
		return
	get_viewport().set_input_as_handled()
	var step := -1 if event.shift_pressed else 1
	order[(index + step + order.size()) % order.size()].grab_focus()


# 只有链路层失败才补测；账号/参数错误不需要再打一次基础网络测试。
static func _should_auto_probe(response: Dictionary) -> bool:
	return int(response.get("status", 0)) == 0 and str(response.get("code", "")) in AUTO_PROBE_ERROR_CODES


static func _error_text(code: String, detail: String = "") -> String:
	if _is_tls_failure(detail):
		return "服务器证书校验失败，连接已到达服务器但证书未被信任。请检查系统时间、代理或安全软件；可在“设置服务器”中测试连通性，或稍后重试。"
	return ERROR_MESSAGES.get(code, "操作未能完成，请重试。")


static func _is_tls_failure(detail: String) -> bool:
	return detail == "RESULT_TLS_HANDSHAKE_ERROR" \
		or detail.contains("MBEDTLS_ERR_X509_CERT_VERIFY_FAILED")


# 探测结果比单次登录失败更能说明失败发生在链路哪一段。
static func _probe_status_text(result: Dictionary, fallback: String) -> String:
	var target: Dictionary = result.get("target", {})
	if str(target.get("stage", "")) == "INSECURE":
		return "服务器地址必须使用 HTTPS；仅本机回环地址允许明文 HTTP。"
	if str(target.get("stage", "")) != "TLS":
		return fallback
	if bool(result.get("baseline", {}).get("ok", false)):
		return "目标服务器证书校验失败：基础网络正常，但目标服务器证书未通过验证。请检查系统时间、代理或安全软件，并联系服务器维护者确认其证书。"
	return "服务器证书校验失败。请检查系统时间、代理或安全软件，并联系服务器维护者确认其证书。"


static func _probe_text(entry: Dictionary) -> String:
	var stage := str(entry.get("stage", "UNKNOWN"))
	var elapsed := int(entry.get("duration_ms", 0))
	if stage == "INVALID":
		return "地址无效"
	var status := int(entry.get("http_status", 0))
	if stage == "HTTP" and status >= 400:
		return "服务器响应异常 %d %dms" % [status, elapsed]
	var label: String = PROBE_STAGE_LABELS.get(stage, "连接失败")
	return "%s %dms" % [label, elapsed]


func set_logger(logger: ClientLog) -> void:
	_log = logger.create_module_logger("account")


func set_log_problem(is_active: bool) -> void:
	if is_instance_valid(_log_unread):
		_log_unread.visible = is_active


func setup(session: Session, ui_style: UiStyleController = null) -> void:
	var is_new_session := _session != session
	if is_new_session:
		if is_instance_valid(_session) and _session.account_state_changed.is_connected(_on_session_account_state_changed):
			_session.account_state_changed.disconnect(_on_session_account_state_changed)
		_session_generation += 1
		_dispose_flow_dialogs()
		_session = session
		_is_busy = false
		_is_checking_server = false
		_is_probing = false
	_disconnect_ui_style(_ui_style)
	_ui_style = ui_style
	if _ui_style != null:
		if not _ui_style.style_changed.is_connected(_apply_login_style):
			_ui_style.style_changed.connect(_apply_login_style)
		if not _ui_style.appearance_transition_starting.is_connected(_on_theme_transition_starting):
			_ui_style.appearance_transition_starting.connect(_on_theme_transition_starting)
	if is_node_ready():
		_apply_login_style()
		_initialize()
		if is_new_session or not is_instance_valid(_flow_dialogs):
			_bind_session()
		elif is_instance_valid(_flow_dialogs):
			_flow_dialogs.setup(self, _session, _ui_style, Callable(self, "get_account_error_text"))


func select_mode(mode: String) -> void:
	if _is_busy:
		return
	match mode:
		OPERATION_LOGIN:
			_mode = Mode.LOGIN
		OPERATION_REGISTER:
			_mode = Mode.REGISTER
		OPERATION_RESET:
			_mode = Mode.RESET
		_:
			return
	_clear_secrets()
	%FeedbackAddress.hide()
	_set_status("")
	_uses_manual_password = false
	_apply_mode()


func report_feedback_result(error: Error) -> void:
	if error == OK:
		return
	%FeedbackAddress.show()
	_set_status("")
	_present_login_error("浏览器没有打开，请手动复制下面的地址。")


func get_account_error_text(code: String) -> String:
	return _error_text(code)


func _apply_login_style() -> void:
	var crystal: bool = _ui_style != null and _ui_style.has_method("is_crystal") and _ui_style.is_crystal()
	var palette: Dictionary = _ui_style.get_accent_palette() if _ui_style != null else {}
	var is_dark: bool = _ui_style != null and _ui_style.is_dark()
	LoginStyle.apply_account_view(self, palette, is_dark, crystal)


func _disconnect_ui_style(style: UiStyleController) -> void:
	if style == null:
		return
	if style.style_changed.is_connected(_apply_login_style):
		style.style_changed.disconnect(_apply_login_style)
	if style.appearance_transition_starting.is_connected(_on_theme_transition_starting):
		style.appearance_transition_starting.disconnect(_on_theme_transition_starting)


func _on_theme_transition_starting(
	expand_new: bool, origin_viewport: Viewport, origin_pos: Vector2
) -> void:
	if not is_visible_in_tree():
		return
	var origin := origin_pos if origin_viewport == get_viewport() else UiStyleController.NO_TRANSITION_ORIGIN
	_ui_style.begin_appearance_transition(get_viewport(), expand_new, origin)


func _on_avatar_gui_input(event: InputEvent) -> void:
	if _ui_style == null or _is_busy or _mode != Mode.LOGIN:
		return
	if not event is InputEventMouseButton:
		return
	var button := event as InputEventMouseButton
	if not button.pressed or button.button_index != MOUSE_BUTTON_LEFT:
		return
	var now := Time.get_ticks_msec()
	if now < _theme_switch_cooldown_until_msec:
		accept_event()
		return
	_theme_switch_cooldown_until_msec = now + THEME_SWITCH_COOLDOWN_MSEC
	var switched := _ui_style.randomize_accent_theme(
		get_viewport(), _avatar_frame.get_global_rect().get_center()
	)
	if not switched:
		_theme_switch_cooldown_until_msec = 0
	accept_event()


func _present_login_error(message: String) -> void:
	var crystal: bool = _ui_style != null and _ui_style.has_method("is_crystal") and _ui_style.is_crystal()
	ErrorDialog.present(self, message, "提示", true, crystal)


func _initialize() -> void:
	if _is_initialized:
		return
	_is_initialized = true
	_set_auth_controls_disabled(true)
	UiMotion.bind_interactive_cursors(self)
	UiMotion.bind_tactile_press(_submit, func() -> UiStyleController: return _ui_style)
	_avatar_frame.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	_avatar_frame.gui_input.connect(_on_avatar_gui_input)
	%MenuButton.pressed.connect(_on_menu_button_pressed)
	%MenuPopup.visibility_changed.connect(_on_menu_popup_visibility_changed)
	%Logs.pressed.connect(_on_logs_pressed)
	%Feedback.pressed.connect(_on_feedback_pressed)
	%TogglePassword.toggled.connect(_on_password_visibility_toggled)
	_bind_field_focus(%Username, %UsernameFrame, %UsernameIcon)
	_bind_field_focus(%Password, %PasswordFrame, %PasswordIcon)
	_bind_field_focus(%Confirm, %ConfirmFrame, %ConfirmIcon)
	_bind_field_focus(%Invite, %InviteFrame, %InviteIcon)
	%RemoveAccountDialog.visibility_changed.connect(_on_remove_dialog_visibility_changed)
	_bind_password_ime()
	_fields = {
		"server": %Server,
		"username": %Username,
		"password": %Password,
		"confirm": %Confirm,
		"invite": %Invite,
	}
	for field_name in ["username", "password", "confirm", "invite"]:
		_fields[field_name].text_submitted.connect(_on_form_text_submitted)
	_fields["username"].text_changed.connect(_on_username_text_changed)
	_submit.pressed.connect(_on_submit_pressed_async)
	%SetServer.pressed.connect(_on_set_server_pressed)
	%RegisterLink.pressed.connect(_on_register_link_pressed)
	%ResetLink.pressed.connect(_on_reset_link_pressed)
	%BackToLogin.pressed.connect(_on_back_to_login_pressed)
	%UsePassword.pressed.connect(_on_use_password_pressed)
	%HistoryButton.pressed.connect(_on_history_button_pressed)
	_remember.toggled.connect(_on_remember_toggled)
	_automatic.toggled.connect(_on_automatic_toggled)
	%ServerSave.pressed.connect(_on_server_save_pressed_async)
	%ServerProbe.pressed.connect(_on_server_probe_pressed_async)
	%Server.text_submitted.connect(_on_server_text_submitted_async)
	%ServerDefault.pressed.connect(_on_server_default_pressed)
	%ServerCancel.pressed.connect(_on_server_cancel_requested)
	%ServerDialog.close_requested.connect(_on_server_cancel_requested)
	%RemoveAccountDialog.confirmed.connect(_on_remove_account_confirmed)
	resized.connect(_layout_form)
	_layout_form()


func _set_auth_controls_disabled(is_disabled: bool) -> void:
	for button in [
		%Submit, %Remember, %AutoLogin, %RegisterLink, %ResetLink, %SetServer,
		%HistoryButton, %ServerProbe, %TogglePassword,
	]:
		button.disabled = is_disabled


func _on_menu_popup_visibility_changed() -> void:
	%MenuButton.set_pressed_no_signal(%MenuPopup.visible)


func _on_logs_pressed() -> void:
	%MenuPopup.hide()
	log_requested.emit()


func _on_feedback_pressed() -> void:
	%MenuPopup.hide()
	feedback_requested.emit()


func _on_remove_dialog_visibility_changed() -> void:
	_apply_login_style.call_deferred()


func _bind_session() -> void:
	if not is_instance_valid(_session) or not is_node_ready():
		return
	if not _session.account_state_changed.is_connected(_on_session_account_state_changed):
		_session.account_state_changed.connect(_on_session_account_state_changed)
	if not is_instance_valid(_flow_dialogs) and _session.has_signal("interaction_requested"):
		_flow_dialogs = AccountFlowDialogs.new()
		add_child(_flow_dialogs)
		_flow_dialogs.setup(self, _session, _ui_style, Callable(self, "get_account_error_text"))
		_flow_dialogs.operation_completed.connect(_present_response)
		_flow_dialogs.login_confirmation_requested.connect(_confirm_registration_login)
		_flow_dialogs.exit_requested.connect(_on_flow_exit_requested)
	_sync_selected()
	_set_auth_controls_disabled(_is_busy or _is_probing)
	if bool(_session.get_login_defaults().get("storage_error", false)):
		_log_warn("account_state", "STORAGE_ERROR", "login storage was not ready", "initializing")


func _dispose_flow_dialogs() -> void:
	if not is_instance_valid(_flow_dialogs):
		return
	_flow_dialogs.dispose()
	remove_child(_flow_dialogs)
	_flow_dialogs.queue_free()
	_flow_dialogs = null


func _on_flow_exit_requested() -> void:
	exit_requested.emit()


func _on_form_text_submitted(_text: String) -> void:
	_on_submit_pressed_async()


func _on_submit_pressed_async() -> void:
	_send_async()


func _on_username_text_changed(text: String) -> void:
	_username_changed(text)


func _on_register_link_pressed() -> void:
	select_mode("register")


func _on_reset_link_pressed() -> void:
	select_mode("reset")


func _on_back_to_login_pressed() -> void:
	select_mode("login")


func _on_use_password_pressed() -> void:
	_uses_manual_password = true
	_apply_mode()
	%Password.grab_focus()


func _on_remember_toggled(_is_pressed: bool) -> void:
	_options_changed(false)


func _on_automatic_toggled(_is_pressed: bool) -> void:
	_options_changed(true)


func _on_server_save_pressed_async() -> void:
	_save_server_async()


func _on_server_probe_pressed_async() -> void:
	_probe_server_async()


func _on_server_text_submitted_async(_text: String) -> void:
	_save_server_async()


func _on_server_default_pressed() -> void:
	%Server.text = Defaults.get_default_server()


func _on_server_cancel_requested() -> void:
	_cancel_server()


func _on_remove_account_confirmed() -> void:
	_remove_record()


func _apply_mode() -> void:
	if not is_instance_valid(_session):
		return
	var is_login_mode := _mode == Mode.LOGIN
	var is_signed_in: bool = not _session.get_session().is_empty()
	var is_saved_login := (
		is_login_mode and not _uses_manual_password and bool(_remembered().get("remember", false))
	)
	_apply_mode_visibility(is_login_mode, is_saved_login, is_signed_in)
	_apply_mode_copy()
	_apply_submit_text()
	_sync_status_area()
	_update_focus_chain()


func _apply_mode_visibility(is_login_mode: bool, is_saved_login: bool, is_signed_in: bool) -> void:
	%TopSpacer.custom_minimum_size.y = LOGIN_TOP_SPACER_HEIGHT if is_login_mode else OTHER_TOP_SPACER_HEIGHT
	%AvatarBlock.visible = is_login_mode
	%AvatarGap.visible = is_login_mode
	%BrandTitle.visible = is_login_mode
	%FormTopGap.visible = is_login_mode
	%BackToLogin.visible = not is_login_mode
	%ModeTitle.visible = not is_login_mode
	%ModeHelp.visible = _mode == Mode.RESET
	%ConfirmFrame.visible = not is_login_mode
	%InviteFrame.visible = not is_login_mode
	%PasswordFrame.visible = not is_saved_login
	%SavedLogin.visible = is_saved_login
	%HistoryButton.visible = is_login_mode
	%Options.visible = is_login_mode
	%RegisterRow.visible = is_login_mode and not is_signed_in
	_form.visible = not is_signed_in


func _apply_mode_copy() -> void:
	%ModeTitle.text = "注册账号" if _mode == Mode.REGISTER else "忘记密码"
	%Username.placeholder_text = "新用户名" if _mode == Mode.RESET else "用户名"
	%Password.placeholder_text = "新密码" if _mode == Mode.RESET else "密码"
	%Confirm.placeholder_text = "确认新密码" if _mode == Mode.RESET else "确认密码"
	%Invite.placeholder_text = "已使用的邀请码" if _mode == Mode.RESET else "邀请码"


func _apply_submit_text() -> void:
	var submit_texts := BUSY_SUBMIT_TEXTS if _is_busy else IDLE_SUBMIT_TEXTS
	_submit.text = submit_texts.get(_mode, IDLE_SUBMIT_TEXTS[Mode.LOGIN])


func _focus_order() -> Array[Control]:
	var order: Array[Control] = []
	if _fields.is_empty():
		return order
	if _fields["username"].is_visible_in_tree():
		order.append(_fields["username"])
	for field_name in ["password", "confirm", "invite"]:
		var field: LineEdit = _fields[field_name]
		if field.is_visible_in_tree():
			order.append(field)
	if %UsePassword.is_visible_in_tree() and not %UsePassword.disabled:
		order.append(%UsePassword)
	for control in [_remember, _automatic, _submit, %HistoryButton]:
		if control.is_visible_in_tree() and not control.disabled:
			order.append(control)
	return order


# 显式同步 focus_next/previous，保留键盘与辅助功能的常规导航语义。
func _update_focus_chain() -> void:
	var order := _focus_order()
	if order.size() < 2:
		return
	for index in order.size():
		var next: Control = order[(index+1)%order.size()]
		var previous: Control = order[(index-1+order.size())%order.size()]
		order[index].focus_next = order[index].get_path_to(next)
		order[index].focus_previous = order[index].get_path_to(previous)


func _remembered() -> Dictionary:
	if not is_instance_valid(_session):
		return {}
	for entry: Dictionary in _session.get_history():
		if str(entry.get("username", "")) == _fields["username"].text:
			return entry
	return {}


func _sync_selected() -> void:
	_is_syncing = true
	var defaults: Dictionary = _session.get_login_defaults()
	_fields["username"].text = str(defaults.get("username", ""))
	_fields["server"].text = str(defaults.get("server", ""))
	_remember.set_pressed_no_signal(bool(defaults.get("remember", false)))
	_automatic.set_pressed_no_signal(bool(defaults.get("auto_login", false)))
	_clear_secrets()
	_uses_manual_password = false
	_is_syncing = false
	_apply_mode()


func _username_changed(_text: String) -> void:
	if _is_syncing or _is_busy or _mode != Mode.LOGIN:
		return
	var entry := _remembered()
	_remember.set_pressed_no_signal(bool(entry.get("remember", false)))
	_automatic.set_pressed_no_signal(bool(entry.get("auto_login", false)))
	_fields["password"].clear()
	_uses_manual_password = false
	_apply_mode()


func _options_changed(is_auto_login_toggle: bool) -> void:
	if _is_syncing or _is_busy:
		return
	if is_auto_login_toggle and _automatic.button_pressed:
		_remember.set_pressed_no_signal(true)
	if not is_auto_login_toggle and not _remember.button_pressed:
		_automatic.set_pressed_no_signal(false)
	var entry := _remembered()
	if bool(entry.get("remember", false)):
		var result: Dictionary = _session.set_login_options(
			str(entry.get("username", "")), _remember.button_pressed, _automatic.button_pressed
		)
		if not bool(result.get("ok", false)):
			_remember.set_pressed_no_signal(bool(entry.get("remember", false)))
			_automatic.set_pressed_no_signal(bool(entry.get("auto_login", false)))
			_log_warn("account_state", str(result.get("code", "")), "set_login_options failed", "failed", true)
			_set_status("登录选项保存失败，请重试。")
	_apply_mode()


func _send_async() -> void:
	if _is_busy or not is_instance_valid(_session):
		return
	var session := _session
	var generation := _session_generation
	var operation: String = OPERATION_BY_MODE.get(_mode, OPERATION_LOGIN)
	if not _validate_passwords(operation):
		return
	%FeedbackAddress.hide()
	_sync_status_area()
	var response: Dictionary
	if operation == OPERATION_LOGIN and %SavedLogin.visible:
		response = await session.login_saved_async(_fields["username"].text)
	else:
		var fields := {"username": _fields["username"].text, "password": _fields["password"].text}
		if operation == OPERATION_REGISTER:
			fields["invite_code"] = _fields["invite"].text.strip_edges()
		elif operation == OPERATION_RESET:
			fields = {
				"new_username": _fields["username"].text,
				"new_password": _fields["password"].text,
				"invite_code": _fields["invite"].text.strip_edges(),
			}
		response = await session.perform_auth_operation_async(
			operation, str(session.get_login_defaults().get("server", "")), fields,
			_remember.button_pressed if operation == OPERATION_LOGIN else false,
			_automatic.button_pressed if operation == OPERATION_LOGIN else false,
		)
	if not _is_current_session(session, generation):
		return
	_present_response(operation, response)
	_apply_mode()


func _on_session_account_state_changed(state: Dictionary) -> void:
	_apply_busy_state(state)
	var code := str(state.get("code", ""))
	if code in ACCOUNT_SELECTION_CODES:
		_sync_selected()
	if int(state.get("phase", -1)) == Session.AccountPhase.SIGNED_IN:
		_clear_secrets()
	if not _is_checking_server or code == "SERVER_CHANGED":
		_report_state(state)


func _apply_busy_state(state: Dictionary) -> void:
	_is_busy = int(state.get("phase", -1)) == Session.AccountPhase.BUSY
	for field_name in ["username", "password", "confirm", "invite", "server"]:
		_fields[field_name].editable = not _is_busy
	for button in [
		_submit, _remember, _automatic, %BackToLogin, %RegisterLink, %ResetLink,
		%HistoryButton, %UsePassword, %SetServer, %ServerSave, %ServerDefault,
		%ServerProbe, %TogglePassword,
	]:
		button.disabled = _is_busy or _is_probing


func _report_state(state: Dictionary) -> void:
	var code := str(state.get("code", ""))
	if code in INTERACTION_REQUIRED_CODES:
		_set_status("")
		return
	if _is_error_code(code):
		_show_error(code, str(state.get("detail", "")))
	elif code == Session.CODE_PENDING:
		_set_status("")
	else:
		_set_status(_error_text(code, str(state.get("detail", ""))))
	if bool(state.get("storage_error", false)):
		var phase: String = Session.PHASE_NAMES.get(state.get("phase"), "signed_out")
		_log_warn("account_state", "STORAGE_ERROR", "account storage failed during %s" % phase, phase)


func _on_menu_button_pressed() -> void:
	if not _menu_trigger.consume_open_request():
		return
	%HistoryPopup.hide()
	var available := get_window().get_visible_rect().size
	var bottom: Vector2 = %MenuButton.get_global_transform_with_canvas() * Vector2(0, %MenuButton.size.y)
	var popup_position := Vector2(available.x - MENU_POPUP_RIGHT_OFFSET, bottom.y + MENU_POPUP_VERTICAL_GAP)
	_popup(%MenuPopup, popup_position, MENU_POPUP_SIZE)
	UiMotion.reveal_overlay(%MenuPopup/MenuItems, Vector2(1.0, 0.0), -4.0, UiMotion.OVERLAY_OPEN_DURATION, _ui_style)
	(%Logs if %SetServer.disabled else %SetServer).grab_focus.call_deferred()


func _popup(window: Window, popup_position: Vector2, requested: Vector2i) -> void:
	var available := get_window().get_visible_rect().size
	var extent := Vector2i(
		mini(requested.x, int(available.x) - POPUP_MAX_SIZE_PADDING),
		mini(requested.y, int(available.y) - POPUP_MAX_SIZE_PADDING)
	)
	var minimum_position := Vector2(POPUP_EDGE_PADDING, POPUP_EDGE_PADDING)
	var maximum_position := (
		available - Vector2(extent) - minimum_position
	).max(minimum_position)
	popup_position = popup_position.clamp(minimum_position, maximum_position)
	window.content_scale_mode = Window.CONTENT_SCALE_MODE_CANVAS_ITEMS
	window.content_scale_size = Vector2i.ZERO
	window.content_scale_factor = 1
	window.popup(Rect2i(Vector2i(popup_position), extent))


func _on_history_button_pressed() -> void:
	if _is_busy:
		return
	if not _history_trigger.consume_open_request():
		return
	%MenuPopup.hide()
	for child in %HistoryRows.get_children():
		if child != %HistoryEmpty:
			%HistoryRows.remove_child(child)
			child.queue_free()
	var history: Array[Dictionary] = _session.get_history()
	%HistoryEmpty.visible = history.is_empty()
	for entry: Dictionary in history:
		var row := HISTORY_ROW_SCENE.instantiate() as LoginAccountRow
		row.configure(str(entry.get("username", "")))
		row.choose_requested.connect(_on_history_row_choose_requested)
		row.remove_requested.connect(_on_history_row_remove_requested)
		%HistoryRows.add_child(row)
	UiMotion.bind_interactive_cursors(%HistoryRows)
	var anchor: Control = %UsernameFrame
	var popup_position := anchor.get_global_transform_with_canvas() * Vector2(0, anchor.size.y + HISTORY_POPUP_GAP)
	var popup_height := mini(
		HISTORY_POPUP_MAX_HEIGHT,
		maxi(HISTORY_POPUP_MIN_HEIGHT, history.size() * HISTORY_ROW_HEIGHT + HISTORY_POPUP_VERTICAL_PADDING)
	)
	_popup(%HistoryPopup, popup_position, Vector2i(int(anchor.size.x), popup_height))
	UiMotion.reveal_overlay(
		%HistoryPopup/HistoryScroll, Vector2(0.5, 0.0), -4.0, UiMotion.OVERLAY_OPEN_DURATION, _ui_style
	)


func _on_history_row_choose_requested(username: String) -> void:
	%HistoryPopup.hide()
	_session.select_account(username)


func _on_history_row_remove_requested(username: String) -> void:
	%HistoryPopup.hide()
	_removing = username
	%RemoveAccountDialog.dialog_text = (
		"移除“%s”的本机账号记录和已记住的登录状态？不会删除服务器账号或聊天、语音缓存。" % username
	)
	%RemoveAccountDialog.popup_centered()


func _remove_record() -> void:
	var response: Dictionary = _session.remove_account(_removing)
	_removing = ""
	if not bool(response.get("ok", false)):
		_log_warn("account_state", str(response.get("code", "")), "remove_account failed", "failed", true)
		_set_status("移除本机账号记录失败，请重试。")


func _log_warn(
	event: String, code: String, detail: String, phase: String = "failed", is_user_initiated: bool = false
) -> void:
	if _log != null:
		_log.report_failure(
			event,
			{"code": code, "detail": detail},
			{"level": "WARN", "phase": phase, "user_initiated": is_user_initiated}
		)


func _on_set_server_pressed() -> void:
	%MenuPopup.hide()
	if _is_busy:
		return
	%Server.text = _session.get_login_defaults().server
	_set_server_status("")
	%ProbeResult.text = ""
	%ProbeResult.visible = false
	_apply_probe_state()
	%ServerDialog.exclusive = false
	ModalWindowLayout.present(
		%ServerDialog, %ServerDialog/Panel, null, SERVER_DIALOG_PRESENT_OFFSET, SERVER_DIALOG_SIZE
	)
	ModalExclusivePolicy.activate(%ServerDialog)
	%Server.grab_focus()


func _set_server_status(text: String) -> void:
	%ServerStatus.text = text
	%ServerStatus.visible = not text.is_empty()


func _save_server_async() -> void:
	if _is_busy or _is_probing or not is_instance_valid(_session):
		return
	var session := _session
	var generation := _session_generation
	_set_server_status("正在验证服务器…")
	_is_checking_server = true
	var response: Dictionary = await session.set_server_async(%Server.text)
	if not _is_current_session(session, generation) or not is_instance_valid(%ServerDialog):
		return
	_is_checking_server = false
	if not %ServerDialog.visible:
		return
	if bool(response.get("ok", false)):
		%ServerDialog.hide()
	else:
		var message := _error_text(str(response.get("code", "")), str(response.get("detail", "")))
		_set_server_status(message)
		if _should_auto_probe(response):
			await _probe_server_async(message)


func _probe_server_async(status_text: String = "") -> void:
	if _is_probing or _is_busy or _is_checking_server or not is_instance_valid(_session):
		return
	var session := _session
	var generation := _session_generation
	var address := ServerAddress.normalize(%Server.text)
	if address.is_empty():
		%ProbeResult.text = "基础网络：未测试\n目标服务器：地址无效"
		%ProbeResult.visible = true
		return
	_is_probing = true
	_apply_probe_state()
	_set_server_status("正在测试网络连通性…")
	var result: Dictionary = await session.probe_connectivity_async(address)
	if not _is_current_session(session, generation) or not is_instance_valid(%ServerDialog):
		return
	_is_probing = false
	_apply_probe_state()
	if not %ServerDialog.visible or bool(result.get("cancelled", false)):
		return
	_set_server_status(_probe_status_text(result, status_text))
	var baseline: Dictionary = result.get("baseline", {})
	var target: Dictionary = result.get("target", {})
	%ProbeResult.text = "基础网络：%s\n目标服务器：%s" % [_probe_text(baseline), _probe_text(target)]
	%ProbeResult.visible = true


func _apply_probe_state() -> void:
	for button in [%ServerProbe, %ServerSave, %ServerDefault]:
		button.disabled = _is_busy or _is_probing
	%ServerCancel.disabled = _is_busy


func _cancel_server() -> void:
	if _is_busy and %ServerDialog.visible:
		_session.cancel()
	_session.cancel_probe()
	%ServerDialog.hide()


func _layout_form() -> void:
	%FormMargin.theme_type_variation = &"LoginCompactMargin" if size.x < COMPACT_FORM_WIDTH else &"LoginFormMargin"


func _clear_secrets() -> void:
	if %TogglePassword != null:
		%TogglePassword.set_pressed_no_signal(false)
		_set_password_visibility(false)
	for field_name in ["password", "confirm", "invite"]:
		_fields[field_name].clear()


func _on_password_visibility_toggled(is_shown: bool) -> void:
	_set_password_visibility(is_shown)


func _set_password_visibility(is_shown: bool) -> void:
	%Password.secret = not is_shown
	%TogglePassword.icon = EYE_OFF_ICON if is_shown else EYE_ICON
	%TogglePassword.tooltip_text = "隐藏密码" if is_shown else "显示密码"
	if _is_password_field_focused():
		_sync_password_ime()
		_sync_password_ime.call_deferred()


func _bind_password_ime() -> void:
	if input_service != null and input_service.get_script() == InputService:
		push_warning("Account view is using the null input port; check its platform resource injection.")
	_ime_controller = input_service.create_ime_controller() if input_service != null else null
	for control in [%Password, %Confirm, %TogglePassword]:
		control.focus_entered.connect(_on_password_focus_entered)
		control.focus_exited.connect(_on_password_focus_exited)
	visibility_changed.connect(_on_visibility_changed)


func _on_visibility_changed() -> void:
	if not is_visible_in_tree():
		_set_password_ime_locked(false)


func _is_password_field_focused() -> bool:
	if not is_inside_tree() or is_queued_for_deletion() or not is_visible_in_tree():
		return false
	for node_path in ["%Password", "%Confirm", "%TogglePassword"]:
		var control := get_node_or_null(node_path) as Control
		if is_instance_valid(control) and control.has_focus():
			return true
	return false


func _on_password_focus_entered() -> void:
	_sync_password_ime()
	_sync_password_ime.call_deferred()


func _on_password_focus_exited() -> void:
	_sync_password_ime.call_deferred()


func _sync_password_ime() -> void:
	_set_password_ime_locked(_is_password_field_focused())


func _set_password_ime_locked(is_locked: bool) -> void:
	if is_locked:
		if input_service != null:
			input_service.set_ime_active(false)
		if not _is_ime_locked:
			_is_ime_locked = true
			if _ime_controller != null:
				_ime_controller.set_english(true)
	elif _is_ime_locked:
		_is_ime_locked = false
		if _ime_controller != null:
			_ime_controller.set_english(false)
		if input_service != null:
			input_service.set_ime_active(true)


func _bind_field_focus(field: LineEdit, frame: PanelContainer, icon: TextureRect) -> void:
	field.focus_entered.connect(func() -> void: _style_field_frame(frame, icon, true))
	field.focus_exited.connect(func() -> void: _style_field_frame(frame, icon, false))


func _style_field_frame(frame: PanelContainer, icon: TextureRect, is_focused: bool) -> void:
	var palette: Dictionary = _ui_style.get_accent_palette() if _ui_style != null else {}
	var is_dark: bool = _ui_style != null and _ui_style.is_dark()
	LoginStyle.style_field_frame(frame, icon, is_focused, palette, is_dark)


func _is_error_code(code: String) -> bool:
	return code in ERROR_CODES


func _is_current_session(session: Session, generation: int) -> bool:
	return (
		is_inside_tree()
		and not is_queued_for_deletion()
		and is_instance_valid(session)
		and session == _session
		and generation == _session_generation
	)


func _set_status(text: String) -> void:
	_status.text = text
	_sync_status_area()


func _sync_status_area() -> void:
	_status.visible = not _status.text.is_empty()
	%StatusArea.visible = _status.visible or %FeedbackAddress.visible


func _show_error(code: String, detail: String = "") -> void:
	var message := _error_text(code, detail)
	_set_status("")
	_present_login_error(message)


func _validate_passwords(operation: String) -> bool:
	if operation != OPERATION_LOGIN and _fields["password"].text != _fields["confirm"].text:
		_set_status("")
		_present_login_error("两次输入的密码不一致。")
		return false
	return true


func _present_response(operation: String, response: Dictionary) -> void:
	if bool(response.get("interaction", false)):
		return
	if bool(response.get("ok", false)):
		_clear_secrets()
		if operation != OPERATION_LOGIN:
			select_mode(OPERATION_LOGIN)
			_present_success(operation, response)
	elif not bool(response.get("storage_error", false)):
		var code := str(response.get("code", ""))
		if _is_error_code(code):
			_show_error(code, str(response.get("detail", "")))
		else:
			_set_status(_error_text(code, str(response.get("detail", ""))))


func _present_success(operation: String, response: Dictionary) -> void:
	if operation == OPERATION_REGISTER:
		var message := "已确认上次注册成功，请使用原账号登录。" if bool(response.get("recovered", false)) else "注册成功，请登录。"
		if bool(response.get("storage_error", false)):
			message += " 本地恢复记录未能清理，请用原账号登录确认。"
		_set_status(message)
	else:
		_set_status("账号重置成功，请使用新账号登录。")


func _confirm_registration_login(username: String) -> void:
	select_mode(OPERATION_LOGIN)
	_fields["username"].text = username
	_uses_manual_password = true
	_apply_mode()
	_set_status("请使用原账号密码登录，以确认上次注册是否成功。")
