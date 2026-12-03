extends RefCounted
## 头像取景视图模型：计算缩放与偏移，并通过注入的设置存储持久化。

const SettingsStore = preload("res://src/storage/settings_store.gd")
const ZOOM_MIN := 0.6
const ZOOM_MAX := 2.4
const OFFSET_LIMIT := 0.4
const PANEL_CENTER := Vector2(0.5, 0.5)
const SETTINGS_SECTION := "framing"
const DEFAULT_ZOOM := 1.2
const DEFAULT_OFFSET := Vector2(-0.02280702, 0.109756045)

var _settings: SettingsStore
var _zoom := DEFAULT_ZOOM
var _offset := DEFAULT_OFFSET


func _init(settings: SettingsStore = null) -> void:
	_settings = settings if settings != null else SettingsStore.new()


func zoom_by(factor: float) -> void:
	if is_finite(factor) and factor > 0:
		_zoom = clampf(_zoom * factor, ZOOM_MIN, ZOOM_MAX)


func pan_by(delta: Vector2, panel_size: Vector2) -> void:
	if panel_size.x <= 0 or panel_size.y <= 0 or not delta.is_finite():
		return
	_offset = (_offset + delta / panel_size).clamp(-Vector2.ONE * OFFSET_LIMIT, Vector2.ONE * OFFSET_LIMIT)


func reset() -> void:
	_zoom = DEFAULT_ZOOM
	_offset = DEFAULT_OFFSET


func get_zoom() -> float:
	return _zoom


func get_offset() -> Vector2:
	return _offset


func get_state() -> Dictionary:
	return {"zoom": _zoom, "offset": _offset}


func get_transform(panel: Vector2, canvas: Vector2) -> Transform2D:
	if canvas.x <= 0 or canvas.y <= 0 or panel.x <= 0 or panel.y <= 0:
		return Transform2D.IDENTITY
	var factor := minf(panel.x / canvas.x, panel.y / canvas.y) * _zoom
	return Transform2D(0.0, Vector2.ONE * factor, 0.0, panel * (PANEL_CENTER + _offset))


func save_settings() -> Error:
	_settings.set_value(SETTINGS_SECTION, "zoom", _zoom)
	_settings.set_value(SETTINGS_SECTION, "offset", _offset)
	return _settings.save_settings()


func load_settings() -> Error:
	var result: Error = _settings.load_settings()
	if result != OK:
		return result if result == ERR_FILE_NOT_FOUND else ERR_INVALID_DATA
	var zoom: Variant = _settings.get_value(SETTINGS_SECTION, "zoom", null)
	var offset: Variant = _settings.get_value(SETTINGS_SECTION, "offset", null)
	if not (zoom is float or zoom is int) or not offset is Vector2:
		return ERR_INVALID_DATA
	var restored_zoom := float(zoom)
	var restored_offset: Vector2 = offset
	if not is_finite(restored_zoom) or not restored_offset.is_finite():
		return ERR_INVALID_DATA
	_zoom = clampf(restored_zoom, ZOOM_MIN, ZOOM_MAX)
	_offset = restored_offset.clamp(-Vector2.ONE * OFFSET_LIMIT, Vector2.ONE * OFFSET_LIMIT)
	return OK
