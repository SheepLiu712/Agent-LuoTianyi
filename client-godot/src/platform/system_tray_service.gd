extends Resource
signal restore_requested
signal quit_requested

func is_supported() -> bool:
	return false

func attach(_host: Node, _icon: Texture2D, _tooltip: String) -> bool:
	return false

func set_active(_enabled: bool) -> void:
	pass

func detach() -> void:
	pass
