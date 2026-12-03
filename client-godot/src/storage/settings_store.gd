extends Resource
## 设置存储契约。默认实现不持久化；调用方必须检查 save_settings() 的返回值。


func load_settings() -> Error:
	return ERR_UNAVAILABLE


func get_value(_section: String, _key: String, fallback: Variant = null) -> Variant:
	return fallback


func set_value(_section: String, _key: String, _value: Variant) -> void:
	pass


func save_settings() -> Error:
	return ERR_UNAVAILABLE


func clear_section(_section: String) -> Error:
	return ERR_UNAVAILABLE
