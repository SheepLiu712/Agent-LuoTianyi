extends Control
## 个人资料页：本机头像裁剪/恢复、账号与连接设置（服务器地址测试、记住登录、自动登录）与退出登录。

signal logout_requested

const DEFAULT_ICON := preload("res://assets/ui/tianyi_icon.png")
const Builder = preload("res://src/ui/setting_row_builder.gd")
const ToggleSwitch = preload("res://src/ui/toggle_switch.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const StatusBanner = preload("res://src/ui/status_banner.gd")
const CROP_SCENE = preload("res://scenes/ui/windows/avatar_crop_dialog.tscn")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const OK_TEXT := "头像已更新。"
const RESET_TEXT := "已恢复天依头像。"
const REJECTED_TEXT := "服务器没有接受这张头像，请换一张图片再试。"
const ERROR_TEXT := {
	"NO_ACCOUNT": "登录后才能设置头像。",
	"IMAGE_READ_FAILED": "这张图片读不出来，换一张试试。",
	"IMAGE_TOO_LARGE": "图片超过 6 MB，请换一张小一点的。",
	"IMAGE_FORMAT": "只支持 PNG、JPG、WebP 格式的图片。",
	"AVATAR_WRITE_FAILED": "头像保存失败，请重试。",
}

var _source: Node
var _account_session: Node
var _crop: Window
var _connection_built := false
var _server_input: LineEdit
var _probe_btn: Button
var _probe_status: Label
var _remember_toggle: ToggleSwitch
var _autologin_toggle: ToggleSwitch
var _autologin_row: Control
var _syncing_login_opts := false

@onready var _preview: TextureRect = %Preview
@onready var _account: Label = %Account
@onready var _pick: Button = %PickButton
@onready var _reset: Button = %ResetButton
@onready var _result: Label = %Result
@onready var _dialog: FileDialog = %FileDialog


func set_avatar_source(source: Node) -> void:
	if _source != null and _source.avatar_changed.is_connected(_sync):
		_source.avatar_changed.disconnect(_sync)
	if _source != null and _source.has_signal("upload_rejected") \
			and _source.upload_rejected.is_connected(_on_source_upload_rejected):
		_source.upload_rejected.disconnect(_on_source_upload_rejected)
	_source = source
	if source == null:
		if is_node_ready():
			_sync("user", null)
		return
	source.avatar_changed.connect(_sync)
	if source.has_signal("upload_rejected"):
		source.upload_rejected.connect(_on_source_upload_rejected)
	if is_node_ready():
		_sync("user", source.get_texture("user"))


func set_account_session(session: Node) -> void:
	_account_session = session
	if is_node_ready():
		_sync_account_connection()


func _ready() -> void:
	_build_connection_card()
	UiMotion.bind_interactive_cursors(self)
	_pick.pressed.connect(func(): _dialog.popup_centered_ratio(0.6))
	_reset.pressed.connect(_reset_avatar)
	%LogoutButton.pressed.connect(func(): logout_requested.emit())
	_dialog.file_selected.connect(_apply_path)
	_dialog.canceled.connect(_dialog.hide)
	_sync("user", _source.get_texture("user") if _source != null else null)
	_sync_account_connection()


func _build_connection_card() -> void:
	if _connection_built:
		return
	_connection_built = true
	var col := get_node("Column") as VBoxContainer
	var title_node := col.get_node_or_null("Title") as Control
	if title_node != null:
		var badge_row := HBoxContainer.new()
		badge_row.add_theme_constant_override("separation", 10)
		col.add_child(badge_row)
		col.move_child(badge_row, title_node.get_index())
		title_node.reparent(badge_row)
		badge_row.add_child(Builder.make_badge("账号 · 同步至服务器", "cloud"))
	var card := Builder.make_card("账号与连接")
	col.add_child(card.card)
	var logout_card := col.get_node_or_null("LogoutCard")
	if logout_card != null:
		col.move_child(card.card, logout_card.get_index())
	_server_input = LineEdit.new()
	_server_input.custom_minimum_size = Vector2(236, 34)
	_server_input.theme_type_variation = &"SettingsLineEdit"
	_server_input.placeholder_text = "https://..."
	_probe_btn = Button.new()
	_probe_btn.text = "测试"
	_probe_btn.custom_minimum_size = Vector2(64, 34)
	_probe_btn.theme_type_variation = &"SettingsButton"
	_probe_btn.pressed.connect(_on_probe_server)
	var srv_row := Builder.add_row(card.body, "服务器地址", "仅支持 HTTPS 或本机回环地址", [_server_input, _probe_btn])
	_probe_status = _find_sub_label(srv_row)
	_remember_toggle = ToggleSwitch.new()
	_remember_toggle.toggled.connect(_on_login_options_toggled)
	Builder.add_row(card.body, "记住登录状态", "", [_remember_toggle])
	_autologin_toggle = ToggleSwitch.new()
	_autologin_toggle.toggled.connect(_on_login_options_toggled)
	_autologin_row = Builder.add_row(card.body, "自动登录", "需要先开启「记住登录状态」", [_autologin_toggle])


func _sync_account_connection() -> void:
	if not _connection_built:
		return
	var has_acc := _account_session != null and _account_session.has_method("get_login_defaults")
	_server_input.editable = has_acc
	_probe_btn.disabled = not has_acc
	_remember_toggle.disabled = not has_acc
	if not has_acc:
		_server_input.text = ""
		Builder.set_row_disabled(_autologin_row, true)
		return
	var defaults: Dictionary = _account_session.get_login_defaults()
	var sess: Dictionary = _account_session.get_session() if _account_session.has_method("get_session") else {}
	var server := str(sess.get("server", defaults.get("server", "")))
	_server_input.text = server
	_syncing_login_opts = true
	var rem := bool(defaults.get("remember", false))
	var auto := bool(defaults.get("auto_login", false))
	_remember_toggle.set_pressed_no_signal(rem)
	_autologin_toggle.set_pressed_no_signal(auto and rem)
	Builder.set_row_disabled(_autologin_row, not rem)
	_syncing_login_opts = false


func _on_login_options_toggled(_pressed: bool) -> void:
	if _syncing_login_opts or _account_session == null:
		return
	var rem := _remember_toggle.button_pressed
	if not rem and _autologin_toggle.button_pressed:
		_syncing_login_opts = true
		_autologin_toggle.set_pressed_no_signal(false)
		_syncing_login_opts = false
	Builder.set_row_disabled(_autologin_row, not rem)
	var sess: Dictionary = _account_session.get_session() if _account_session.has_method("get_session") else {}
	var username := str(sess.get("username", ""))
	if username.is_empty():
		return
	var res: Dictionary = _account_session.set_login_options(username, rem, _autologin_toggle.button_pressed and rem)
	if not bool(res.get("ok", false)):
		_sync_account_connection()
		ErrorDialog.present(self, "登录状态选项保存失败，请重试。")


func _on_probe_server() -> void:
	if _account_session == null or not _account_session.has_method("probe_connectivity"):
		return
	var addr := _server_input.text.strip_edges()
	if addr.is_empty():
		return
	_probe_btn.disabled = true
	if _probe_status != null:
		_probe_status.text = "正在测试服务器连通性…"
	var res: Dictionary = await _account_session.probe_connectivity(addr)
	if not is_inside_tree():
		return
	_probe_btn.disabled = false
	if _probe_status != null:
		_probe_status.text = "服务器连通正常（仅支持 HTTPS 或本机回环地址）" if bool(res.get("ok", false)) else "连接探测未通过，请检查地址、网络或证书。"


func _sync(side: String, texture: Texture2D) -> void:
	if side != "user":
		return
	_preview.texture = texture if texture != null else DEFAULT_ICON
	var username: String = _source.get_username() if _source != null else ""
	_account.text = username if not username.is_empty() else "—"
	var enabled := _source != null and not username.is_empty()
	_pick.disabled = not enabled
	_reset.disabled = not enabled or texture == null


func _on_source_upload_rejected(side: String) -> void:
	if side != "user" or not is_node_ready():
		return
	_show(REJECTED_TEXT, false)


func _apply_path(path: String) -> void:
	if _source == null or not _source.has_method("open_image"):
		_finish({"ok": false, "code": "IMAGE_READ_FAILED"}, OK_TEXT)
		return
	var opened: Dictionary = _source.open_image(path)
	if not opened.ok:
		_finish(opened, OK_TEXT)
		return
	var image: Image = opened.image
	if not is_instance_valid(_crop):
		_crop = CROP_SCENE.instantiate()
		_crop.saved.connect(_crop_saved)
		add_child(_crop)
	_crop.present(image)


func _crop_saved(image: Image) -> void:
	_finish(_source.apply_image("user", image), OK_TEXT)


func _reset_avatar() -> void:
	_finish(_source.reset("user"), RESET_TEXT)


func _finish(result: Dictionary, ok_text: String) -> void:
	var code := str(result.get("code", ""))
	var ok := bool(result.get("ok", false))
	if ok:
		_show(ok_text, true)
	else:
		_result.text = ""
		ErrorDialog.present(self, ERROR_TEXT.get(code, "头像设置失败，请重试。"))


func _show(text: String, ok: bool) -> void:
	_result.text = text
	_result.visible = not text.is_empty()
	StatusBanner.apply_surface_status(null, _result, "success" if ok else "error")


func apply_theme_palette(_palette: Dictionary, dark: bool) -> void:
	Builder.apply_dark_surfaces(self, dark)


static func _find_sub_label(node: Node) -> Label:
	for child in node.find_children("*", "Label", true, false):
		if child.has_meta("ps_muted_label"):
			return child as Label
	return null
