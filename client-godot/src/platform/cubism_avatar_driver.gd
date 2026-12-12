extends "res://src/avatar/avatar_driver.gd"
## 面向项目的 Live2D 边界：只允许主线程调用；原生插件动态调用集中在此实现。

const MAPPING_PATH := "res://assets/live2d/live2d_interface_config.json"
const MODEL_EXTENSION := ".model3.json"
const MODEL_CLASS := "GDCubismUserModel"
const CUSTOM_EFFECT_CLASS := "GDCubismEffectCustom"
const BREATH_EFFECT_CLASS := "GDCubismEffectBreath"
# Cubism 插件 PlaybackProcessMode 的 MANUAL 值；运行时扩展无可预加载脚本类型。
const PLAYBACK_MODE_MANUAL := 2
const PLAYBACK_MODE_PROPERTY := &"playback_process_mode"
const MOTION_PRIORITY_NORMAL := 2
const FRAME_EPSILON_SECONDS := 0.000001
const HIT_ALPHA_THRESHOLD := 0.01
const BLINK_PERIOD_SECONDS := 4.5
const BLINK_START_SECONDS := 4.32
const BLINK_PEAK_SECONDS := 4.41
const BLINK_HALF_DURATION_SECONDS := 0.09
const GAZE_RETAIN_PER_FRAME := 0.85
const GAZE_REFERENCE_FPS := 60.0
const MOUSE_FOLLOW_HEAD_MAX := 30.0
const MOUSE_FOLLOW_BODY_MAX := 10.0
const MOUSE_FOLLOW_HEAD_STIFFNESS := 170.0
const MOUSE_FOLLOW_HEAD_DAMPING := 13.0
const MOUSE_FOLLOW_BODY_STIFFNESS := 110.0
const MOUSE_FOLLOW_BODY_DAMPING := 10.0
const MOUSE_FOLLOW_MAX_STEP := 0.05
const MOUSE_FOLLOW_LIMIT_RATIO := 1.25
const NO_MOUTH_OVERRIDE := -1.0
const DESCRIPTOR_KEYS: Array[String] = ["character_id", "resource_id", "model_path", "mapping_path"]
const EYE_PARAMETERS: Array[String] = ["ParamEyeBallX", "ParamEyeBallY"]
const EYE_OPEN_PARAMETERS: Array[String] = ["ParamEyeLOpen", "ParamEyeROpen"]
const MOUTH_PARAMETER := "ParamMouthOpenY"
const HEAD_ANGLE_PARAMETERS: Array[String] = ["ParamAngleX", "ParamAngleY", "ParamAngleZ"]
const BODY_ANGLE_PARAMETER := "ParamBodyAngleX"
const OPTIONAL_MODEL_FILES: Array[String] = ["Physics", "Pose", "UserData"]

var _frame_phase: float = 0.0
var _since_update: float = 0.0
var _model: Node2D
# 插件参数没有 GDScript 类型；只通过 Object.get/set 访问已校验的对象。
var _parameters: Dictionary[String, Object] = {}
var _mapping: Dictionary = {}
var _expression: String = ""
var _mouth_override: float = NO_MOUTH_OVERRIDE
var _base_mouth: float = NO_MOUTH_OVERRIDE
var _elapsed: float = 0.0
var _character_id: String = ""
var _resource_id: String = ""
var _expression_eyes: Dictionary[String, Vector2] = {}
var _eye_base: Vector2 = Vector2.ONE
var _gaze: Vector2 = Vector2.ZERO
var _mouse_follow_target: Vector2 = Vector2.ZERO
var _mouse_follow_enabled := true
var _mouse_bounce := false
var _mouse_follow_head: Vector2 = Vector2.ZERO
var _mouse_follow_head_velocity: Vector2 = Vector2.ZERO
var _mouse_follow_body := 0.0
var _mouse_follow_body_velocity := 0.0
var _touch_meshes: Dictionary[MeshInstance2D, String] = {}
var _canvas_size: Vector2 = Vector2.ZERO
var _motion_groups: Array = []


func _process(delta: float) -> void:
	if not is_instance_valid(_model):
		return
	_frame_phase += delta
	_since_update += delta
	var interval := 1.0 / float(get_target_fps())
	if _frame_phase + FRAME_EPSILON_SECONDS < interval:
		return
	_frame_phase = fmod(maxf(0.0, _frame_phase - interval), interval)
	var elapsed := _since_update
	_since_update = 0.0
	_model.call(&"advance", elapsed)


func load_character(descriptor_path: String) -> Error:
	if not FileAccess.file_exists(descriptor_path):
		return ERR_FILE_NOT_FOUND
	var raw: Variant = JSON.parse_string(FileAccess.get_file_as_string(descriptor_path))
	if not raw is Dictionary:
		return ERR_INVALID_DATA
	var descriptor: Dictionary = raw
	for key in DESCRIPTOR_KEYS:
		var value: Variant = descriptor.get(key)
		if not value is String or str(value).is_empty():
			return ERR_INVALID_DATA
	var result := load_avatar(str(descriptor.get("model_path", "")), str(descriptor.get("mapping_path", "")))
	if result == OK:
		_character_id = str(descriptor.get("character_id", ""))
		_resource_id = str(descriptor.get("resource_id", ""))
	return result


func load_avatar(model_path: String, mapping_path: String = MAPPING_PATH) -> Error:
	if not _cubism_classes_available():
		return ERR_UNAVAILABLE
	if not model_path.ends_with(MODEL_EXTENSION):
		return ERR_INVALID_DATA
	if not FileAccess.file_exists(model_path) or not FileAccess.file_exists(mapping_path):
		return ERR_FILE_NOT_FOUND
	var mapping := _read_mapping(mapping_path)
	if mapping.is_empty():
		return ERR_INVALID_DATA
	var raw: Variant = JSON.parse_string(FileAccess.get_file_as_string(model_path))
	if not raw is Dictionary:
		return ERR_INVALID_DATA
	var data: Dictionary = raw
	var raw_references: Variant = data.get("FileReferences")
	if not raw_references is Dictionary:
		return ERR_INVALID_DATA
	var references: Dictionary = raw_references
	if not _valid_references(references):
		return ERR_INVALID_DATA
	var checked := _check_model_files(model_path, references)
	if checked != OK:
		return checked
	var nodes := _instantiate_avatar_nodes(model_path)
	if nodes.is_empty():
		return ERR_UNAVAILABLE
	var candidate: Node2D = nodes["model"]
	var effects: Node = nodes["effects"]
	var canvas: Dictionary = candidate.call(&"get_canvas_info")
	if canvas.is_empty():
		candidate.free()
		return ERR_INVALID_DATA
	_install_avatar(candidate, effects, mapping, model_path, references, canvas)
	return OK


static func _cubism_classes_available() -> bool:
	if not ClassDB.class_exists(MODEL_CLASS) or not ClassDB.class_exists(CUSTOM_EFFECT_CLASS):
		return false
	if not ClassDB.class_exists(BREATH_EFFECT_CLASS):
		return false
	return true


func _instantiate_avatar_nodes(model_path: String) -> Dictionary:
	var candidate := ClassDB.instantiate(MODEL_CLASS) as Node2D
	var effects := ClassDB.instantiate(CUSTOM_EFFECT_CLASS) as Node
	var breath := ClassDB.instantiate(BREATH_EFFECT_CLASS) as Node
	if candidate == null or effects == null or breath == null:
		for node in [candidate, effects, breath]:
			if is_instance_valid(node):
				node.free()
		return {}
	candidate.set(PLAYBACK_MODE_PROPERTY, PLAYBACK_MODE_MANUAL)
	candidate.add_child(breath)
	candidate.add_child(effects)
	candidate.set(&"assets", model_path)
	return {"model": candidate, "effects": effects}


func _install_avatar(
	candidate: Node2D,
	effects: Node,
	mapping: Dictionary,
	model_path: String,
	references: Dictionary,
	canvas: Dictionary
) -> void:
	# 校验完候选模型再替换现有模型；失败不破坏当前已加载角色。
	if is_instance_valid(_model):
		_model.free()
	_model = candidate
	_mapping = mapping
	_canvas_size = canvas.get("size_in_pixels", Vector2.ZERO)
	var motions: Dictionary = candidate.call(&"get_motions")
	_motion_groups = motions.keys()
	_character_id = ""
	_resource_id = ""
	effects.connect(&"cubism_process", _on_cubism_process)
	_mouth_override = NO_MOUTH_OVERRIDE
	_elapsed = 0.0
	_frame_phase = 0.0
	_since_update = 0.0
	_gaze = Vector2.ZERO
	_mouse_follow_target = Vector2.ZERO
	_reset_mouse_follow_state()
	add_child(candidate)
	# 插件在 _ready 里会按 assets 再加载一次模型并重建参数对象，必须等重载后再索引。
	_index_model(model_path, references)
	_index_touch_meshes()
	apply_expression("normal")


func set_target_fps(fps: int) -> void:
	super.set_target_fps(fps)
	_frame_phase = 0.0


func apply_expression(command: String) -> bool:
	if not is_instance_valid(_model):
		return false
	var projection: Dictionary = _mapping.get("expression_projection", {})
	var selected := str(projection.get(command, command))
	var expressions: Variant = _model.call(&"get_expressions")
	if not (selected in expressions):
		push_warning("Live2D expression unavailable: %s" % selected)
		return false
	_model.call(&"start_expression", selected)
	_expression = selected
	_eye_base = _expression_eyes.get(selected, Vector2.ONE)
	var mouth_projection: Dictionary = _mapping.get("mouth_value_projection", {})
	_base_mouth = float(mouth_projection.get(selected, NO_MOUTH_OVERRIDE))
	return true


func play_motion(group: String, index: int = 0) -> bool:
	if not is_instance_valid(_model):
		return false
	var motions: Dictionary = _model.call(&"get_motions")
	if not motions.has(group) or index < 0 or index >= int(motions.get(group, 0)):
		return false
	_model.call(&"start_motion", group, index, MOTION_PRIORITY_NORMAL)
	return true


func set_mouth_openness(value: float) -> void:
	if is_instance_valid(_model):
		_mouth_override = NO_MOUTH_OVERRIDE if value < 0.0 else clampf(value, 0.0, 1.0)


func set_mouse_follow_target(target: Vector2) -> void:
	if _mouse_follow_enabled and target.is_finite():
		_mouse_follow_target = target.clamp(-Vector2.ONE, Vector2.ONE)


func configure_mouse_follow(enabled: bool, bounce: bool) -> void:
	if enabled == _mouse_follow_enabled and bounce == _mouse_bounce:
		return
	_mouse_follow_enabled = enabled
	_mouse_bounce = bounce
	_reset_mouse_follow_state()
	if not enabled:
		_mouse_follow_target = Vector2.ZERO
		_write_follow_angles()
	elif bounce:
		_mouse_follow_head = _gaze * MOUSE_FOLLOW_HEAD_MAX
		_mouse_follow_body = _gaze.x * MOUSE_FOLLOW_BODY_MAX


func hit_test(local_position: Vector2) -> Array[String]:
	var areas: Array[String] = []
	if not local_position.is_finite():
		return areas
	for node: MeshInstance2D in _touch_meshes:
		if not is_instance_valid(node) or node.mesh == null:
			continue
		var area: String = _touch_meshes.get(node, "")
		if areas.has(area) or not node.is_visible_in_tree() or node.modulate.a <= HIT_ALPHA_THRESHOLD:
			continue
		var point := node.to_local(to_global(local_position))
		if _mesh_has_point(node, point):
			areas.append(area)
	return areas


func _mesh_has_point(node: MeshInstance2D, point: Vector2) -> bool:
	var bounds := node.mesh.get_aabb()
	var bounds_rect := Rect2(Vector2(bounds.position.x, bounds.position.y), Vector2(bounds.size.x, bounds.size.y))
	if not bounds_rect.has_point(point):
		return false
	if node.mesh.get_surface_count() == 0:
		return false
	var arrays := node.mesh.surface_get_arrays(0)
	if arrays.size() <= maxi(Mesh.ARRAY_VERTEX, Mesh.ARRAY_INDEX):
		return false
	var raw_vertices: Variant = arrays[Mesh.ARRAY_VERTEX]
	var raw_indices: Variant = arrays[Mesh.ARRAY_INDEX]
	if not (raw_vertices is PackedVector2Array or raw_vertices is PackedVector3Array):
		return false
	if not raw_indices is PackedInt32Array:
		return false
	var indices: PackedInt32Array = raw_indices
	for index in range(0, indices.size() - 2, 3):
		var triangle := PackedVector2Array()
		for offset in 3:
			var vertex_index := indices[index + offset]
			if vertex_index < 0 or vertex_index >= raw_vertices.size():
				break
			var vertex: Variant = raw_vertices[vertex_index]
			triangle.append(Vector2(vertex.x, vertex.y))
		if triangle.size() == 3 and Geometry2D.is_point_in_polygon(point, triangle):
			return true
	return false


func get_status() -> Dictionary:
	if not is_instance_valid(_model):
		return {
			"loaded": false, "canvas_size": Vector2.ZERO, "character_id": "", "resource_id": "",
			"expression": "", "motion_groups": [], "mouth_openness": 0.0,
			"eye_openness": Vector2.ZERO, "gaze": Vector2.ZERO,
		}
	var mouth := _mouth_override if _mouth_override >= 0.0 else _base_mouth
	if mouth < 0.0:
		mouth = _get_parameter_value(MOUTH_PARAMETER)
	return {
		"loaded": true, "canvas_size": _canvas_size, "character_id": _character_id, "resource_id": _resource_id,
		"expression": _expression, "motion_groups": _motion_groups.duplicate(), "mouth_openness": mouth,
		"gaze": Vector2(_get_parameter_value(EYE_PARAMETERS[0]), _get_parameter_value(EYE_PARAMETERS[1])),
		"eye_openness": Vector2(
			_get_parameter_value(EYE_OPEN_PARAMETERS[0]), _get_parameter_value(EYE_OPEN_PARAMETERS[1])
		),
	}


func _get_parameter_value(id: String) -> float:
	var parameter: Object = _parameters.get(id)
	return float(parameter.get(&"value")) if is_instance_valid(parameter) else 0.0


func _set_parameter_value(id: String, value: float) -> void:
	var parameter: Object = _parameters.get(id)
	if is_instance_valid(parameter):
		parameter.set(&"value", value)


func _on_cubism_process(_source: Object, delta: float) -> void:
	_elapsed += delta
	_gaze = _gaze.lerp(_mouse_follow_target, 1.0 - pow(GAZE_RETAIN_PER_FRAME, delta * GAZE_REFERENCE_FPS))
	for index in EYE_PARAMETERS.size():
		_set_parameter_value(EYE_PARAMETERS[index], _gaze[index])
	# 随包模型没有 EyeBlink 组，只能用实际的睁眼参数做眨眼。
	var blink_phase := fmod(_elapsed, BLINK_PERIOD_SECONDS)
	var openness := 1.0
	if blink_phase > BLINK_START_SECONDS:
		openness = absf(blink_phase - BLINK_PEAK_SECONDS) / BLINK_HALF_DURATION_SECONDS
	for index in EYE_OPEN_PARAMETERS.size():
		_set_parameter_value(EYE_OPEN_PARAMETERS[index], _eye_base[index] * openness)
	var mouth := _mouth_override if _mouth_override >= 0.0 else _base_mouth
	if mouth >= 0.0:
		_set_parameter_value(MOUTH_PARAMETER, mouth)
	_update_mouse_follow(delta)


func _update_mouse_follow(delta: float) -> void:
	if not _mouse_follow_enabled:
		return
	if _mouse_bounce:
		_update_bounce(delta)
	else:
		# 复用旧桌面端的视线插值，避免将上一帧的跟随角度重复叠加。
		if _mouse_follow_target == Vector2.ZERO and _gaze.length_squared() < 0.000001:
			if _mouse_follow_head == Vector2.ZERO:
				return
			_gaze = Vector2.ZERO
		_mouse_follow_head = _gaze * MOUSE_FOLLOW_HEAD_MAX
		_mouse_follow_body = _gaze.x * MOUSE_FOLLOW_BODY_MAX
	_write_follow_angles()


func _update_bounce(delta: float) -> void:
	var step := clampf(delta, 0.0, MOUSE_FOLLOW_MAX_STEP)
	if step <= 0.0:
		return
	var head_target := _mouse_follow_target * MOUSE_FOLLOW_HEAD_MAX
	var head_accel := (
		(head_target - _mouse_follow_head) * MOUSE_FOLLOW_HEAD_STIFFNESS
		- _mouse_follow_head_velocity * MOUSE_FOLLOW_HEAD_DAMPING
	)
	_mouse_follow_head_velocity += head_accel * step
	_mouse_follow_head += _mouse_follow_head_velocity * step
	var body_target := _mouse_follow_target.x * MOUSE_FOLLOW_BODY_MAX
	var body_accel := (
		(body_target - _mouse_follow_body) * MOUSE_FOLLOW_BODY_STIFFNESS
		- _mouse_follow_body_velocity * MOUSE_FOLLOW_BODY_DAMPING
	)
	_mouse_follow_body_velocity += body_accel * step
	_mouse_follow_body += _mouse_follow_body_velocity * step
	var head_limit := MOUSE_FOLLOW_HEAD_MAX * MOUSE_FOLLOW_LIMIT_RATIO
	if absf(_mouse_follow_head.x) > head_limit:
		_mouse_follow_head.x = clampf(_mouse_follow_head.x, -head_limit, head_limit)
		_mouse_follow_head_velocity.x = 0.0
	if absf(_mouse_follow_head.y) > head_limit:
		_mouse_follow_head.y = clampf(_mouse_follow_head.y, -head_limit, head_limit)
		_mouse_follow_head_velocity.y = 0.0
	var body_limit := MOUSE_FOLLOW_BODY_MAX * MOUSE_FOLLOW_LIMIT_RATIO
	if absf(_mouse_follow_body) > body_limit:
		_mouse_follow_body = clampf(_mouse_follow_body, -body_limit, body_limit)
		_mouse_follow_body_velocity = 0.0


func _write_follow_angles() -> void:
	_set_parameter_value(
		HEAD_ANGLE_PARAMETERS[0],
		clampf(_mouse_follow_head.x, -MOUSE_FOLLOW_HEAD_MAX, MOUSE_FOLLOW_HEAD_MAX)
	)
	_set_parameter_value(
		HEAD_ANGLE_PARAMETERS[1],
		clampf(_mouse_follow_head.y, -MOUSE_FOLLOW_HEAD_MAX, MOUSE_FOLLOW_HEAD_MAX)
	)
	_set_parameter_value(
		HEAD_ANGLE_PARAMETERS[2],
		clampf(
			-_mouse_follow_head.x * _mouse_follow_head.y / MOUSE_FOLLOW_HEAD_MAX,
			-MOUSE_FOLLOW_HEAD_MAX,
			MOUSE_FOLLOW_HEAD_MAX
		)
	)
	_set_parameter_value(
		BODY_ANGLE_PARAMETER, clampf(_mouse_follow_body, -MOUSE_FOLLOW_BODY_MAX, MOUSE_FOLLOW_BODY_MAX)
	)


func _reset_mouse_follow_state() -> void:
	_mouse_follow_head = Vector2.ZERO
	_mouse_follow_head_velocity = Vector2.ZERO
	_mouse_follow_body = 0.0
	_mouse_follow_body_velocity = 0.0


func _check_model_files(model_path: String, references: Dictionary) -> Error:
	var files: Array = [references.get("Moc", "")]
	files.append_array(references.get("Textures", []))
	for optional in OPTIONAL_MODEL_FILES:
		if references.has(optional):
			files.append(references.get(optional))
	for entry: Dictionary in references.get("Expressions", []):
		files.append(entry.get("File", ""))
	var motions: Dictionary = references.get("Motions", {})
	for group: Array in motions.values():
		for motion: Dictionary in group:
			files.append(motion.get("File", ""))
	for file: String in files:
		var resource_path := model_path.get_base_dir().path_join(file)
		# 导出后纹理是导入资源，不是散落的 PNG 文件。
		if not FileAccess.file_exists(resource_path) and not ResourceLoader.exists(resource_path):
			return ERR_FILE_NOT_FOUND
	return OK


func _index_model(model_path: String, references: Dictionary) -> void:
	_parameters.clear()
	for value: Variant in _model.call(&"get_parameters"):
		if value is Object and is_instance_valid(value):
			var parameter: Object = value
			_parameters[str(parameter.get(&"id"))] = parameter
	_expression_eyes.clear()
	for expression: Dictionary in references.get("Expressions", []):
		var path := model_path.get_base_dir().path_join(str(expression.get("File", "")))
		var raw: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
		if not raw is Dictionary:
			push_warning("Invalid Cubism expression JSON: " + path)
			continue
		var expression_data: Dictionary = raw
		var raw_parameters: Variant = expression_data.get("Parameters", [])
		if not raw_parameters is Array:
			continue
		var eyes := Vector2.ONE
		for parameter: Variant in raw_parameters:
			if not parameter is Dictionary:
				continue
			var index := EYE_OPEN_PARAMETERS.find(str(parameter.get("Id", "")))
			var value: Variant = parameter.get("Value")
			if index < 0 or not (value is float or value is int):
				continue
			match parameter.get("Blend", "Add"):
				"Add":
					eyes[index] += float(value)
				"Multiply":
					eyes[index] *= float(value)
				"Overwrite":
					eyes[index] = float(value)
		_expression_eyes[str(expression.get("Name", ""))] = eyes.clamp(Vector2.ZERO, Vector2.ONE)


func _index_touch_meshes() -> void:
	_touch_meshes.clear()
	var meshes: Dictionary = _model.call(&"get_meshes")
	var touch_mapping: Dictionary = _mapping.get("touch_meshes", {})
	for area: String in touch_mapping:
		var ids: Array = touch_mapping.get(area, [])
		for id: String in ids:
			var mesh: Variant = meshes.get(id)
			if mesh is MeshInstance2D:
				_touch_meshes[mesh] = area


func _read_mapping(mapping_path: String) -> Dictionary:
	var raw: Variant = JSON.parse_string(FileAccess.get_file_as_string(mapping_path))
	if not raw is Dictionary:
		return {}
	var mapping: Dictionary = raw
	var expressions: Variant = mapping.get("expression_projection")
	var mouths: Variant = mapping.get("mouth_value_projection")
	var touches: Variant = mapping.get("touch_meshes", {})
	if not (expressions is Dictionary and mouths is Dictionary and touches is Dictionary):
		return {}
	if not _valid_expression_projection(expressions):
		return {}
	if not _valid_mouth_projection(mouths):
		return {}
	if not _valid_touch_mapping(touches):
		return {}
	return mapping


static func _valid_expression_projection(expressions: Dictionary) -> bool:
	for key: Variant in expressions:
		if not key is String or not expressions.get(key) is String:
			return false
	return true


static func _valid_mouth_projection(mouths: Dictionary) -> bool:
	for key: Variant in mouths:
		var value: Variant = mouths.get(key)
		if not key is String or not (value is float or value is int) or not is_finite(float(value)):
			return false
	return true


static func _valid_touch_mapping(touches: Dictionary) -> bool:
	for key: Variant in touches:
		var ids: Variant = touches.get(key)
		if not key is String or not ids is Array:
			return false
		for id: Variant in ids:
			if not id is String:
				return false
	return true


func _valid_references(references: Dictionary) -> bool:
	var moc: Variant = references.get("Moc")
	var textures: Variant = references.get("Textures")
	if not moc is String or str(moc).is_empty() or not textures is Array or textures.is_empty():
		return false
	if not _valid_reference_textures(textures):
		return false
	if not _valid_reference_optional(references):
		return false
	var expressions: Variant = references.get("Expressions", [])
	var motions: Variant = references.get("Motions", {})
	if not expressions is Array or not motions is Dictionary:
		return false
	if not _valid_reference_expressions(expressions):
		return false
	return _valid_reference_motions(motions)


static func _valid_reference_textures(textures: Array) -> bool:
	for texture: Variant in textures:
		if not texture is String or str(texture).is_empty():
			return false
	return true


static func _valid_reference_optional(references: Dictionary) -> bool:
	for optional in OPTIONAL_MODEL_FILES:
		if references.has(optional) and not references.get(optional) is String:
			return false
	return true


static func _valid_reference_expressions(expressions: Array) -> bool:
	for expression: Variant in expressions:
		if not expression is Dictionary:
			return false
		if not expression.get("Name") is String or not expression.get("File") is String:
			return false
	return true


static func _valid_reference_motions(motions: Dictionary) -> bool:
	for group: Variant in motions.values():
		if not group is Array:
			return false
		for motion: Variant in group:
			if not motion is Dictionary or not motion.get("File") is String:
				return false
	return true
