extends Control
## 角色展示面板：封装驱动、取景、指针交互与未读动态卡片。

signal avatar_touched(areas: Array[String])
signal dynamic_requested(post: Dictionary)

const WindowSystem = preload("res://src/platform/window_system.gd")
const SettingsStore = preload("res://src/storage/settings_store.gd")
const Driver = preload("res://src/avatar/avatar_driver.gd")
const Framing = preload("res://src/avatar/avatar_framing.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const Tokens = preload("res://src/ui/design_tokens.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const ClientPreferences = preload("res://src/application/client_preferences.gd")
const LocalAssetStore = preload("res://src/storage/local_asset_store.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const Ripple = preload("res://src/avatar/touch_ripple.gd")
const DEFAULT_AVATAR_BG := preload("res://assets/ui/bg2.jpg")
const CHARACTER_DESCRIPTOR_PATH := "res://assets/live2d/character.json"
const CARD_RADIUS_CRYSTAL := 12
const CARD_RADIUS_FLAT := 10
const WHEEL_ZOOM_STEP := 1.1
const CARD_PRESS_SCALE := Vector2.ONE * 0.97
const CARD_PRESS_SECONDS := 0.07
const CARD_RELEASE_SECONDS := 0.12
const CARD_PRESS_COLOR := Color(0.92, 0.96, 0.99, 1)

@export var window_system: WindowSystem = WindowSystem.new()
@export var settings: SettingsStore = SettingsStore.new()

@onready var _driver: Driver = %Driver
@onready var _identity_name: Label = $Heading/Identity/Name
@onready var _companion: Label = $Heading/Identity/Companion

var _framing: Framing
var _is_dragging := false
var _ui_style: UiStyleController
var _prefs: ClientPreferences
var _local_assets: LocalAssetStore
var _is_window_focused := true
var _heading_style: StyleBoxFlat
var _dynamic_post: Dictionary = {}
var _is_dynamic_opening := false
var _card_tween: Tween
var _log: ModuleLogger
var _is_minimized := false
var _is_paused := false
var _has_process_state := false


func _ready() -> void:
	_apply_ui_style()
	_framing = Framing.new(settings)
	if _driver.load_character(CHARACTER_DESCRIPTOR_PATH) != OK:
		ErrorDialog.present(self, "角色资源缺失，请重新解压完整程序。")
		return
	var restored: Error = _framing.load_settings()
	if restored != OK and restored != ERR_FILE_NOT_FOUND and _log != null:
		_log.warn(
			"avatar_applied",
			{
				"code": "INVALID_CONFIG",
				"phase": "failed",
				"detail": "avatar framing restore failed: %s" % error_string(restored)
			}
		)
	resized.connect(_layout_avatar)
	_layout_avatar()
	gui_input.connect(_handle_pointer)
	%Heading.gui_input.connect(_handle_heading_input)


func _notification(what: int) -> void:
	if what == NOTIFICATION_WM_WINDOW_FOCUS_IN:
		_is_window_focused = true
	elif what == NOTIFICATION_WM_WINDOW_FOCUS_OUT:
		_is_window_focused = false
		_reset_pointer_follow()
		if _is_dragging:
			_is_dragging = false
			mouse_default_cursor_shape = Control.CURSOR_ARROW
			_save()
	elif what == NOTIFICATION_WM_MOUSE_EXIT:
		_reset_pointer_follow()


func _input(event: InputEvent) -> void:
	if event is InputEventMouseMotion and is_visible_in_tree():
		_update_pointer_follow((event as InputEventMouseMotion).position)


func _process(_delta: float) -> void:
	var is_minimized: bool = window_system.is_minimized(get_window())
	var should_pause_inactive := _prefs != null and bool(_prefs.get_value("avatar_pause_on_inactive"))
	var is_paused := not is_visible_in_tree() or is_minimized or (should_pause_inactive and not _is_window_focused)
	if not _has_process_state or is_minimized != _is_minimized:
		_driver.visible = not is_minimized
	if not _has_process_state or is_paused != _is_paused:
		_driver.process_mode = Node.PROCESS_MODE_DISABLED if is_paused else Node.PROCESS_MODE_INHERIT
	_is_minimized = is_minimized
	_is_paused = is_paused
	_has_process_state = true


func set_logger(logger: ClientLog) -> void:
	_log = logger.create_module_logger("app") if logger != null else null


func set_unread_dynamic(post: Dictionary) -> void:
	_cancel_card_tween()
	_dynamic_post = post.duplicate(true) if not post.is_empty() else {}
	var should_show_card := _prefs == null or bool(_prefs.get_value("avatar_show_unread_card"))
	%Heading.visible = should_show_card and not post.is_empty()
	if post.is_empty():
		_companion.text = ""
		%Heading.tooltip_text = ""
		return
	_identity_name.text = "%s · 未读动态" % post.get("author_name", "洛天依")
	_companion.text = post.get("content", "")
	%Heading.tooltip_text = post.get("content", "")


func set_personalization(prefs: ClientPreferences, local_assets: LocalAssetStore = null) -> void:
	if _prefs != null and _prefs.values_changed.is_connected(_on_prefs_changed):
		_prefs.values_changed.disconnect(_on_prefs_changed)
	_prefs = prefs
	_local_assets = local_assets
	if _prefs != null:
		_prefs.values_changed.connect(_on_prefs_changed)
	if is_node_ready():
		_apply_personalization()


func get_framing_state() -> Dictionary:
	if _framing != null:
		return _framing.get_state()
	return {"zoom": Framing.DEFAULT_ZOOM, "offset": Framing.DEFAULT_OFFSET}


func reset_framing() -> void:
	if _framing == null:
		return
	_framing.reset()
	_layout_avatar()
	_save()


func set_ui_style(style: UiStyleController) -> void:
	if _ui_style != null and _ui_style.style_changed.is_connected(_apply_ui_style):
		_ui_style.style_changed.disconnect(_apply_ui_style)
	_ui_style = style
	if _ui_style != null:
		_ui_style.style_changed.connect(_apply_ui_style)
	if is_node_ready():
		_apply_ui_style()


func apply_expression(command: String) -> bool:
	return _driver.apply_expression(command) if is_instance_valid(_driver) else false


func set_mouth_openness(value: float) -> void:
	if is_instance_valid(_driver):
		_driver.set_mouth_openness(value)


func _on_prefs_changed(_keys: Array[String]) -> void:
	_apply_personalization()


func _apply_personalization() -> void:
	if _prefs == null or not is_node_ready():
		return
	if is_instance_valid(_driver):
		if not bool(_prefs.get_value("avatar_eye_follow")):
			_driver.set_gaze(Vector2.ZERO)
		_driver.set_mouse_follow_enabled(bool(_prefs.get_value("avatar_mouse_bounce")))
	%Heading.visible = bool(_prefs.get_value("avatar_show_unread_card")) and not _dynamic_post.is_empty()
	_apply_avatar_background()
	_apply_avatar_fps()


func _apply_avatar_background() -> void:
	var bg := get_node_or_null("Stage/Background") as TextureRect
	if bg == null:
		return
	var bg_path := str(_prefs.get_value("avatar_bg_path"))
	var custom_tex: Texture2D
	if _local_assets != null and not bg_path.is_empty():
		custom_tex = _local_assets.load_texture(bg_path)
	bg.texture = custom_tex if custom_tex != null else DEFAULT_AVATAR_BG


func _apply_avatar_fps() -> void:
	if is_instance_valid(_driver):
		_driver.set_target_fps(int(_prefs.get_value("avatar_fps")))


func _apply_ui_style() -> void:
	if _ui_style == null or not is_node_ready():
		return
	var is_crystal: bool = _ui_style.is_crystal()
	var card_radius := CARD_RADIUS_CRYSTAL if is_crystal else CARD_RADIUS_FLAT
	if _heading_style == null:
		_heading_style = _duplicate_flat_style(%Heading.get_theme_stylebox("panel"))
		%Heading.add_theme_stylebox_override("panel", _heading_style)
	var heading_color := (
		Tokens.NIGHT_SURFACE
		if _ui_style.is_dark()
		else (Tokens.AVATAR_HEADING_CRYSTAL if is_crystal else Tokens.AVATAR_HEADING_FLAT)
	)
	_ui_style.apply_surface_style(_heading_style, "AvatarHeadingSurface.panel", heading_color)
	_companion.add_theme_color_override("font_color", _ui_style.get_semantic_color("muted"))
	_apply_border_overlay_style(is_crystal, card_radius)
	_apply_stage_clip_style(card_radius)


func _apply_stage_clip_style(card_radius: int) -> void:
	var stage := get_node_or_null("%Stage") as Panel
	if stage == null:
		return
	var box := _duplicate_flat_style(stage.get_theme_stylebox("panel"))
	box.set_corner_radius_all(card_radius)
	stage.add_theme_stylebox_override("panel", box)


func _apply_border_overlay_style(is_crystal: bool, card_radius: int) -> void:
	var border_overlay := get_node_or_null("%BorderOverlay") as Panel
	if border_overlay == null:
		return
	var box := _duplicate_flat_style(border_overlay.get_theme_stylebox("panel"))
	box.set_corner_radius_all(card_radius)
	if _ui_style != null and _ui_style.is_dark():
		box.border_color = Color(0, 0, 0, 0)
		box.set_border_width_all(0)
	else:
		box.border_color = (
			_ui_style.get_accent_palette().get("deep", Tokens.ACCENT_DEEP)
			if _ui_style != null and _ui_style.is_yellow_accent()
			else (Tokens.BORDER_CRYSTAL if is_crystal else Tokens.BORDER_FLAT)
		)
		box.set_border_width_all(1)
	border_overlay.add_theme_stylebox_override("panel", box)


func _layout_avatar() -> void:
	var status: Dictionary = _driver.get_status()
	if bool(status.get("loaded", false)):
		_driver.transform = _framing.get_transform(%Stage.size, status.get("canvas_size", Vector2.ZERO))


func _handle_pointer(event: InputEvent) -> void:
	if event is InputEventMouseButton:
		_handle_button(event)
	elif event is InputEventMouseMotion:
		_handle_motion(event)


func _handle_heading_input(event: InputEvent) -> void:
	if _dynamic_post.is_empty() or _is_dynamic_opening:
		return
	if event is InputEventMouseButton and event.pressed and event.button_index == MOUSE_BUTTON_LEFT:
		accept_event()
		_animate_dynamic_open()


func _animate_dynamic_open() -> void:
	var post := _dynamic_post.duplicate(true)
	if post.is_empty():
		return
	_cancel_card_tween()
	var heading := %Heading
	if UiMotion.should_reduce_motion(_ui_style):
		_emit_dynamic_post(post)
		return
	_is_dynamic_opening = true
	heading.pivot_offset = heading.size * 0.5
	_card_tween = create_tween()
	var press := _card_tween.tween_property(heading, "scale", CARD_PRESS_SCALE, CARD_PRESS_SECONDS)
	press.set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_OUT)
	_card_tween.parallel().tween_property(heading, "modulate", CARD_PRESS_COLOR, CARD_PRESS_SECONDS)
	var release := _card_tween.tween_property(heading, "scale", Vector2.ONE, CARD_RELEASE_SECONDS)
	release.set_trans(Tween.TRANS_QUART).set_ease(Tween.EASE_OUT)
	_card_tween.parallel().tween_property(heading, "modulate", Color.WHITE, CARD_RELEASE_SECONDS)
	_card_tween.finished.connect(func() -> void: _finish_dynamic_open(post))


func _finish_dynamic_open(post: Dictionary) -> void:
	_reset_heading_visuals()
	_emit_dynamic_post(post)


func _emit_dynamic_post(post: Dictionary) -> void:
	if not is_visible_in_tree() or _dynamic_post.is_empty() or str(_dynamic_post.get("id", "")) != str(post.get("id", "")):
		return
	dynamic_requested.emit(post)


func _cancel_card_tween() -> void:
	if _card_tween != null and _card_tween.is_valid():
		_card_tween.kill()
	_card_tween = null
	_reset_heading_visuals()


func _reset_heading_visuals() -> void:
	_is_dynamic_opening = false
	if is_instance_valid(%Heading):
		%Heading.scale = Vector2.ONE
		%Heading.modulate = Color.WHITE


func _save() -> void:
	var error: Error = _framing.save_settings()
	if error != OK and _log != null:
		_log.warn(
			"avatar_applied",
			{"code": "SAVE_FAILED", "phase": "failed", "detail": "avatar framing save failed: %s" % error_string(error)}
		)


func _handle_button(event: InputEventMouseButton) -> void:
	if event.button_index == MOUSE_BUTTON_LEFT and event.pressed:
		_handle_touch(event)
	elif event.button_index == MOUSE_BUTTON_RIGHT:
		_is_dragging = event.pressed
		mouse_default_cursor_shape = Control.CURSOR_MOVE if _is_dragging else Control.CURSOR_ARROW
		if not _is_dragging:
			_save()
		accept_event()
	elif event.pressed and event.button_index in [MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]:
		_framing.zoom_by(WHEEL_ZOOM_STEP if event.button_index == MOUSE_BUTTON_WHEEL_UP else 1.0 / WHEEL_ZOOM_STEP)
		_layout_avatar()
		_save()
		accept_event()


func _handle_touch(event: InputEventMouseButton) -> void:
	var local := _driver.to_local(get_global_transform() * event.position)
	var areas: Array[String] = _driver.hit_test(local)
	if not areas.is_empty():
		var ripple := Ripple.new()
		ripple.position = event.position - Ripple.RIPPLE_CENTER_OFFSET
		add_child(ripple)
		avatar_touched.emit(areas)
	accept_event()


func _handle_motion(event: InputEventMouseMotion) -> void:
	if _is_dragging:
		if not Input.is_mouse_button_pressed(MOUSE_BUTTON_RIGHT):
			_is_dragging = false
			mouse_default_cursor_shape = Control.CURSOR_ARROW
			_save()
			return
		_framing.pan_by(event.relative, %Stage.size)
		_layout_avatar()
		accept_event()


func _update_pointer_follow(viewport_position: Vector2) -> void:
	if not is_instance_valid(_driver):
		return
	var stage: Control = %Stage
	var stage_size := stage.size
	if stage_size.x <= 0.0 or stage_size.y <= 0.0:
		return
	var local := stage.get_global_transform_with_canvas().affine_inverse() * viewport_position
	var target := Vector2(
		clampf(local.x / stage_size.x * 2.0 - 1.0, -1.0, 1.0),
		clampf(1.0 - local.y / stage_size.y * 2.0, -1.0, 1.0)
	)
	if _prefs == null or bool(_prefs.get_value("avatar_eye_follow")):
		_driver.set_gaze(target)
	_driver.set_mouse_follow_target(target)


func _reset_pointer_follow() -> void:
	if not is_instance_valid(_driver):
		return
	_driver.set_gaze(Vector2.ZERO)
	_driver.set_mouse_follow_target(Vector2.ZERO)


func _duplicate_flat_style(style: StyleBox) -> StyleBoxFlat:
	var flat := style as StyleBoxFlat
	return flat.duplicate() as StyleBoxFlat if flat != null else StyleBoxFlat.new()
