extends PanelContainer
## 内联状态横幅：统一语义色、边框与可选操作按钮。

signal action_pressed

const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const Tokens = preload("res://src/ui/design_tokens.gd")
const StatusKind = UiStyleController.StatusKind

var _kind: String = StatusKind.MUTED
var _ui_style: UiStyleController

@onready var _message: Label = %Message
@onready var _action: Button = %Action


func _enter_tree() -> void:
	_connect_style()


func _ready() -> void:
	_action.pressed.connect(_on_action_pressed)
	_refresh_appearance()


func _exit_tree() -> void:
	_disconnect_style()


static func apply_surface_status(panel: PanelContainer, label: Label, kind: String, ui_style: UiStyleController = null) -> void:
	var is_crystal := ui_style != null and ui_style.is_crystal()
	var palette: Dictionary[String, Color] = UiStyleController.get_status_palette(kind)
	if label != null:
		label.add_theme_color_override(
			"font_color",
			ui_style.get_status_text_color(kind) if ui_style != null else palette.get("text", Tokens.SETTINGS_INK)
		)
	if panel != null:
		var style := panel.get_theme_stylebox("panel", &"StatusBannerSurface").duplicate() as StyleBoxFlat
		if style != null:
			if ui_style != null:
				ui_style.apply_banner_palette(style, kind)
			else:
				UiStyleController.apply_banner_box(style, kind, is_crystal)
			panel.add_theme_stylebox_override("panel", style)


func set_ui_style(style: UiStyleController) -> void:
	_disconnect_style()
	_ui_style = style
	_connect_style()
	_refresh_appearance()


func set_status(text: String, kind: String = StatusKind.MUTED, action_text: String = "") -> void:
	var clean := text.strip_edges()
	_kind = kind
	if clean.is_empty():
		clear_status()
		return
	_message.text = clean
	_action.text = action_text
	_action.visible = not action_text.strip_edges().is_empty()
	_refresh_appearance()
	show()


func clear_status() -> void:
	_message.text = ""
	_action.visible = false
	hide()


func _connect_style() -> void:
	if _ui_style != null and not _ui_style.style_changed.is_connected(_on_style_changed):
		_ui_style.style_changed.connect(_on_style_changed)


func _disconnect_style() -> void:
	if _ui_style != null and _ui_style.style_changed.is_connected(_on_style_changed):
		_ui_style.style_changed.disconnect(_on_style_changed)


func _on_style_changed() -> void:
	_refresh_appearance()


func _on_action_pressed() -> void:
	action_pressed.emit()


func _refresh_appearance() -> void:
	if is_node_ready():
		apply_surface_status(self, _message, _kind, _ui_style)
