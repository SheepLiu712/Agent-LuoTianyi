class_name HistoryImageSource
extends Node
## 历史图片源抽象：默认实现是 null-object，一律返回不可用。
## `history_image_cache.gd` 覆写全部方法；未注入实现时聊天会话仍可安全调用。
## 这里的 `pass` 与错误返回是刻意的降级行为，不是死代码。

signal history_image_state_changed(id: String, state: Dictionary)

const STATUS_IDLE := "idle"
const STATUS_LOADING := "loading"
const STATUS_READY := "ready"
const STATUS_ERROR := "error"
const CODE_UNAVAILABLE := "IMAGE_SOURCE_UNAVAILABLE"
const KEY_STATUS := "status"
const KEY_TEXTURE := "texture"
const KEY_ORIGINAL_SIZE := "original_size"
const KEY_CODE := "code"


func start(_session: Dictionary) -> void:
	pass


func cancel_downloads() -> void:
	pass


func stop() -> void:
	pass


func get_state(_id: String) -> Dictionary:
	return {
		KEY_STATUS: STATUS_ERROR,
		KEY_TEXTURE: null,
		KEY_ORIGINAL_SIZE: Vector2i.ZERO,
		KEY_CODE: CODE_UNAVAILABLE,
	}


func ensure_loaded(id: String) -> void:
	history_image_state_changed.emit(id, get_state(id))


## 本地发送的图片只有本地副本，缺失时不发起网络请求。
func ensure_local(id: String, _encoded: String = "") -> void:
	history_image_state_changed.emit(id, get_state(id))


func retry(id: String) -> void:
	ensure_loaded(id)


func preview(_id: String, _encoded: String = "") -> Texture2D:
	return null


func store_local(_id: String, _bytes: PackedByteArray) -> Error:
	return ERR_UNAVAILABLE


## 导入完成后刷新已知条目；默认源仍返回明确的不可用状态。
func refresh(ids: Array[String]) -> void:
	for id in ids:
		ensure_loaded(id)


func preview_visual(id: String, encoded: String = "") -> Variant:
	return preview(id, encoded)
