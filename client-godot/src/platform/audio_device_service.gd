extends Resource
## Audio device port; callers need no access to engine audio singletons.
func list_output_devices() -> Array[String]:
	return ["Default"]

func get_output_device() -> String:
	return "Default"

func set_output_device(_device_name: String) -> bool:
	return false

func play_test_tone(_host: Node, _volume_linear: float, _speed: float = 1.0) -> void:
	pass
