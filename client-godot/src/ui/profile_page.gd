extends Control
## 个人资料页：头像裁剪与服务器同步、账号连接探测、登录偏好及退出登录。

signal logout_requested

const SettingsUiFactory = preload("res://src/ui/settings_ui_factory.gd")
const ToggleSwitch = preload("res://src/ui/toggle_switch.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const StatusBanner = preload("res://src/ui/status_banner.gd")
const AvatarSync = preload("res://src/session/avatar_sync.gd")
const AccountSession = preload("res://src/session/account_session.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const ImageCropWindow = preload("res://src/ui/image_crop_window.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const USER_ICON := preload("res://assets/ui/user_icon.png")
const DEFAULT_ICON := preload("res://assets/ui/tianyi_icon.png")
const CROP_SCENE = preload("res://scenes/ui/windows/image_crop_window.tscn")
const AVATAR_DIALOG_RATIO := 0.6
const CONNECTION_HELP := "仅支持 HTTPS 或本机回环地址"
const OK_TEXT := "头像已更新。"
const RESET_TEXT := "已恢复默认头像。"
const REJECTED_TEXT := "服务器没有接受这张头像，请换一张图片再试。"
const ERROR_TEXT: Dictionary[String, String] = {
	AvatarSync.CODE_NO_ACCOUNT: "登录后才能设置头像。",
	AvatarSync.CODE_IMAGE_READ_FAILED: "这张图片读不出来，换一张试试。",
	AvatarSync.CODE_IMAGE_TOO_LARGE: "图片超过 6 MB，请换一张小一点的。",
	AvatarSync.CODE_IMAGE_FORMAT: "只支持 PNG、JPG、WebP 格式的图片。",
	AvatarSync.CODE_AVATAR_WRITE_FAILED: "头像保存失败，请重试。",
}

var _source: AvatarSync
var _account_session: AccountSession
var _ui_style: UiStyleController
var _crop: ImageCropWindow
var _crop_source: AvatarSync
var _side := AvatarSync.SIDE_USER
var _crop_side := ""
var _crop_username := ""
var _is_ui_ready := false
var _has_pending_palette := false
var _pending_palette: Dictionary = {}
var _pending_dark := false
var _is_syncing_login_options := false
var _is_probing := false
var _probe_generation := 0
var _result_kind := StatusBanner.StatusKind.MUTED
var _probe_kind := StatusBanner.StatusKind.MUTED

@onready var _preview: TextureRect = %Preview
@onready var _account: Label = %Account
@onready var _pick: Button = %PickButton
@onready var _reset: Button = %ResetButton
@onready var _result: Label = %Result
@onready var _dialog: FileDialog = %FileDialog
@onready var _server_input: LineEdit = %ServerAddress
@onready var _probe_btn: Button = %ProbeButton
@onready var _probe_status: Label = %ProbeStatus
@onready var _remember_toggle: ToggleSwitch = %RememberLoginToggle
@onready var _autologin_toggle: ToggleSwitch = %AutoLoginToggle
@onready var _autologin_row: Control = %AutoLoginRow


func _ready() -> void:
	_is_ui_ready = true
	UiMotion.bind_interactive_cursors(self)
	_connect_signals()
	_refresh_avatar()
	_sync_account_connection()
	_apply_initial_theme()


func _connect_signals() -> void:
	%MyAvatar.pressed.connect(select_avatar.bind(AvatarSync.SIDE_USER))
	%AgentAvatar.pressed.connect(select_avatar.bind(AvatarSync.SIDE_AGENT))
	_pick.pressed.connect(_on_pick_avatar_pressed)
	_reset.pressed.connect(_on_reset_avatar_pressed)
	%LogoutButton.pressed.connect(_on_logout_button_pressed)
	_dialog.file_selected.connect(_on_avatar_file_selected)
	_dialog.canceled.connect(_dialog.hide)
	_server_input.text_changed.connect(_on_server_address_changed)
	_probe_btn.pressed.connect(_on_probe_button_pressed_async)
	_remember_toggle.toggled.connect(_on_login_options_toggled)
	_autologin_toggle.toggled.connect(_on_login_options_toggled)


func _apply_initial_theme() -> void:
	if _has_pending_palette:
		apply_theme_palette(_pending_palette, _pending_dark)
	elif _ui_style != null:
		apply_theme_palette(_ui_style.get_accent_palette(), _ui_style.is_dark())
	else:
		_on_style_changed()


func _exit_tree() -> void:
	_cancel_probe()
	_disconnect_avatar_source()
	_disconnect_account_session()
	_disconnect_ui_style()


func set_avatar_source(source: AvatarSync) -> void:
	if source == _source:
		return
	_disconnect_avatar_source()
	_source = source
	_crop_source = null
	_crop_username = ""
	if _source != null:
		_source.avatar_changed.connect(_on_avatar_source_changed)
		_source.upload_rejected.connect(_on_avatar_upload_rejected)
	if is_node_ready():
		_dialog.hide()
		if is_instance_valid(_crop):
			_crop.hide()
		_refresh_avatar()
		_set_result_status("", StatusBanner.StatusKind.MUTED)


func set_account_session(session: AccountSession) -> void:
	if session == _account_session:
		return
	_cancel_probe()
	_disconnect_account_session()
	_account_session = session
	if _account_session != null:
		_account_session.account_state_changed.connect(_on_account_state_changed)
	if is_node_ready():
		_sync_account_connection()


func set_ui_style(ui_style: UiStyleController) -> void:
	_disconnect_ui_style()
	_ui_style = ui_style
	if _ui_style != null:
		_ui_style.style_changed.connect(_on_style_changed)
	if _is_ui_ready:
		_on_style_changed()


func apply_theme_palette(palette: Dictionary, is_dark: bool) -> void:
	_pending_palette = palette.duplicate(true)
	_pending_dark = is_dark
	_has_pending_palette = true
	if not _is_ui_ready:
		return
	SettingsUiFactory.apply_dark_surfaces(self, is_dark, palette)
	_on_style_changed()


func _sync_account_connection() -> void:
	if not _is_ui_ready:
		return
	var has_account := _account_session != null
	_server_input.editable = false
	_probe_btn.disabled = not has_account or _is_probing
	_remember_toggle.disabled = not has_account
	_set_probe_status(CONNECTION_HELP, StatusBanner.StatusKind.MUTED)
	if not has_account:
		_server_input.text = ""
		_remember_toggle.set_pressed_no_signal(false)
		_autologin_toggle.set_pressed_no_signal(false)
		SettingsUiFactory.set_row_disabled(_autologin_row, true)
		return
	var defaults := _account_session.get_login_defaults()
	var session := _account_session.get_session()
	_server_input.text = str(session.get("server", defaults.get("server", "")))
	_is_syncing_login_options = true
	var should_remember := bool(defaults.get("remember", false))
	var should_auto_login := bool(defaults.get("auto_login", false))
	_remember_toggle.set_pressed_no_signal(should_remember)
	_autologin_toggle.set_pressed_no_signal(should_auto_login and should_remember)
	SettingsUiFactory.set_row_disabled(_autologin_row, not should_remember)
	_is_syncing_login_options = false


func _on_login_options_toggled(_is_pressed: bool) -> void:
	if _is_syncing_login_options or _account_session == null:
		return
	var should_remember := _remember_toggle.button_pressed
	if not should_remember and _autologin_toggle.button_pressed:
		_autologin_toggle.set_pressed_no_signal(false)
	SettingsUiFactory.set_row_disabled(_autologin_row, not should_remember)
	var session := _account_session.get_session()
	var username := str(session.get("username", ""))
	if username.is_empty():
		return
	var result := _account_session.set_login_options(
		username, should_remember, _autologin_toggle.button_pressed and should_remember
	)
	if not bool(result.get("ok", false)):
		_sync_account_connection()
		ErrorDialog.present(self, "登录状态选项保存失败，请重试。")


func _on_probe_button_pressed_async() -> void:
	if _account_session == null or _is_probing:
		return
	var address := _server_input.text.strip_edges()
	if address.is_empty():
		return
	var session := _account_session
	_probe_generation += 1
	var generation := _probe_generation
	_is_probing = true
	_probe_btn.disabled = true
	_set_probe_status("正在测试服务器连通性…", StatusBanner.StatusKind.INFO)
	var result := await session.probe_connectivity_async(address)
	if not _is_probe_result_current(session, generation):
		return
	_is_probing = false
	_probe_btn.disabled = false
	if bool(result.get("ok", false)):
		_set_probe_status("服务器连通正常（%s）" % CONNECTION_HELP, StatusBanner.StatusKind.SUCCESS)
	else:
		_set_probe_status("连接探测未通过，请检查地址、网络或证书。", StatusBanner.StatusKind.ERROR)


func _is_probe_result_current(session: AccountSession, generation: int) -> bool:
	if not is_inside_tree() or is_queued_for_deletion() or generation != _probe_generation:
		return false
	return is_instance_valid(_probe_btn) and is_instance_valid(session) and session == _account_session


func _on_server_address_changed(_address: String) -> void:
	if _is_probing:
		_cancel_probe()
		_probe_btn.disabled = _account_session == null
		_set_probe_status(CONNECTION_HELP, StatusBanner.StatusKind.MUTED)


func _cancel_probe() -> void:
	_probe_generation += 1
	var was_probing := _is_probing
	_is_probing = false
	if was_probing and is_instance_valid(_account_session):
		_account_session.cancel_probe()


func _on_account_state_changed(_state: Dictionary) -> void:
	_cancel_probe()
	_crop_source = null
	_crop_username = ""
	if is_instance_valid(_crop):
		_crop.hide()
	if is_node_ready():
		_sync_account_connection()


func select_avatar(side: String) -> void:
	if side not in AvatarSync.SIDES:
		return
	_side = side
	%MyAvatar.set_pressed_no_signal(side == AvatarSync.SIDE_USER)
	%AgentAvatar.set_pressed_no_signal(side == AvatarSync.SIDE_AGENT)
	_set_result_status("", StatusBanner.StatusKind.MUTED)
	_refresh_avatar()
	if _source != null:
		_source.refresh()


func _refresh_avatar() -> void:
	_on_avatar_source_changed(
		_side, _source.get_texture(_side) if _source != null else null
	)


func _on_avatar_source_changed(side: String, texture: Texture2D) -> void:
	if side != _side or _preview == null:
		return
	_preview.texture = texture if texture != null else (USER_ICON if side == AvatarSync.SIDE_USER else DEFAULT_ICON)
	var username := _source.get_username() if _source != null else ""
	_account.text = username if not username.is_empty() else "—"
	var is_enabled := _source != null and not username.is_empty()
	_pick.disabled = not is_enabled
	_reset.disabled = not is_enabled or texture == null
	if is_instance_valid(_crop) and username != _crop_username:
		_crop.hide()
		_crop_source = null


func _on_avatar_upload_rejected(side: String) -> void:
	if side == _side and is_node_ready():
		_set_result_status(REJECTED_TEXT, StatusBanner.StatusKind.ERROR)


func _on_pick_avatar_pressed() -> void:
	_crop_side = _side
	_dialog.popup_centered_ratio(AVATAR_DIALOG_RATIO)


func _on_avatar_file_selected(path: String) -> void:
	if _source == null:
		_finish({"ok": false, "code": AvatarSync.CODE_NO_ACCOUNT}, OK_TEXT)
		return
	var opened := _source.open_image(path)
	if not bool(opened.get("ok", false)):
		_finish(opened, OK_TEXT)
		return
	var image := opened.get("image") as Image
	_crop_source = _source
	_crop_username = _source.get_username()
	if not is_instance_valid(_crop):
		_crop = CROP_SCENE.instantiate() as ImageCropWindow
		_crop.saved.connect(_on_crop_dialog_saved)
		var host: Node = get_window()
		if host == null:
			host = self
		host.add_child(_crop)
	if not _crop.present(
		image,
		{
			"title": "设置天依的头像" if _crop_side == AvatarSync.SIDE_AGENT else "设置我的头像",
			"description": "拖动图片选择头像区域，滚轮或滑杆缩放。",
			"aspect": 1.0,
			"target": Vector2i(256, 256),
			"save_text": "保存头像",
		}
	):
		_finish({"ok": false, "code": AvatarSync.CODE_IMAGE_READ_FAILED}, OK_TEXT)


func _on_crop_dialog_saved(image: Image) -> void:
	if _source == null or _crop_source != _source or _crop_username != _source.get_username():
		return
	_finish(_source.apply_image(image, _crop_side), OK_TEXT)


func _on_reset_avatar_pressed() -> void:
	if _source != null:
		_finish(_source.reset(_side), RESET_TEXT)


func _finish(result: Dictionary, ok_text: String) -> void:
	if bool(result.get("ok", false)):
		_set_result_status(ok_text, StatusBanner.StatusKind.SUCCESS)
	else:
		_set_result_status("", StatusBanner.StatusKind.MUTED)
		var code := str(result.get("code", ""))
		ErrorDialog.present(self, str(ERROR_TEXT.get(code, "头像设置失败，请重试。")))


func _set_result_status(text: String, kind: String) -> void:
	_result.text = text
	_result.visible = not text.is_empty()
	_result_kind = kind
	_on_style_changed()


func _set_probe_status(text: String, kind: String) -> void:
	_probe_kind = kind
	if _probe_status != null:
		_probe_status.text = text
		StatusBanner.apply_surface_status(null, _probe_status, kind, _ui_style)


func _on_style_changed() -> void:
	StatusBanner.apply_surface_status(null, _result, _result_kind, _ui_style)
	StatusBanner.apply_surface_status(null, _probe_status, _probe_kind, _ui_style)


func _on_logout_button_pressed() -> void:
	logout_requested.emit()


func _disconnect_avatar_source() -> void:
	if not is_instance_valid(_source):
		return
	if _source.avatar_changed.is_connected(_on_avatar_source_changed):
		_source.avatar_changed.disconnect(_on_avatar_source_changed)
	if _source.upload_rejected.is_connected(_on_avatar_upload_rejected):
		_source.upload_rejected.disconnect(_on_avatar_upload_rejected)


func _disconnect_account_session() -> void:
	if (
		is_instance_valid(_account_session)
		and _account_session.account_state_changed.is_connected(_on_account_state_changed)
	):
		_account_session.account_state_changed.disconnect(_on_account_state_changed)


func _disconnect_ui_style() -> void:
	if _ui_style != null and _ui_style.style_changed.is_connected(_on_style_changed):
		_ui_style.style_changed.disconnect(_on_style_changed)
