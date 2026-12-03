extends Node2D
## 渲染能力端口；原生模型对象与资源由具体实现独占。

const DEFAULT_TARGET_FPS := 60
const SUPPORTED_TARGET_FPS: Array[int] = [30, 60]

var _target_fps := DEFAULT_TARGET_FPS


func set_target_fps(fps: int) -> void:
	if fps in SUPPORTED_TARGET_FPS:
		_target_fps = fps


func get_target_fps() -> int:
	return _target_fps


func load_character(_descriptor_path: String) -> Error:
	return ERR_UNAVAILABLE


func load_avatar(_model_path: String, _mapping_path: String = "") -> Error:
	return ERR_UNAVAILABLE


func apply_expression(_command: String) -> bool:
	return false


func play_motion(_group: String, _index: int = 0) -> bool:
	return false


func set_mouth_openness(_value: float) -> void:
	pass


func set_gaze(_target: Vector2) -> void:
	pass


func set_mouse_follow_target(_target: Vector2) -> void:
	pass


func set_mouse_follow_enabled(_enabled: bool) -> void:
	pass


func hit_test(_position: Vector2) -> Array[String]:
	return []


func get_status() -> Dictionary:
	var motion_groups: Array[String] = []
	return {
		"loaded": false,
		"canvas_size": Vector2.ZERO,
		"character_id": "",
		"resource_id": "",
		"expression": "",
		"motion_groups": motion_groups,
		"mouth_openness": 0.0,
		"eye_openness": Vector2.ZERO,
		"gaze": Vector2.ZERO,
	}
