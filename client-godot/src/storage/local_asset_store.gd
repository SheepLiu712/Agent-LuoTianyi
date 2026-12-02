extends Resource
## Owns local personalization files; UI only receives validated images/textures.
const Attachment = preload("res://src/media/image_attachment.gd")
const AvatarImage = preload("res://src/media/avatar_image.gd")
const AtomicFile = preload("res://src/storage/atomic_file.gd")
const SLOTS := ["chat_wallpaper", "avatar_bg", "local_agent_avatar"]
const EXTENSIONS := ["png", "jpg", "jpeg", "webp"]
const MIME_EXTENSIONS := {"image/png": "png", "image/jpeg": "jpg", "image/webp": "webp"}
@export var data_root := "user://"

func _init(root: String = "user://") -> void:
	data_root = root

func open_image(path: String) -> Dictionary:
	var result := _read_image(path)
	return {"ok": result.ok, "image": result.get("image"), "code": result.code}

func _read_image(path: String) -> Dictionary:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return _failure("IMAGE_READ_FAILED")
	var length := file.get_length()
	if length > Attachment.MAX_BYTES:
		return _failure("IMAGE_TOO_LARGE")
	var bytes := file.get_buffer(length)
	file.close()
	if bytes.size() != length:
		return _failure("IMAGE_READ_FAILED")
	return _decode(bytes)

func _decode(bytes: PackedByteArray) -> Dictionary:
	var mime: String = Attachment.detect_mime(bytes)
	if not MIME_EXTENSIONS.has(mime):
		return _failure("IMAGE_FORMAT")
	if bytes.size() > Attachment.MAX_BYTES:
		return _failure("IMAGE_TOO_LARGE")
	var result: Dictionary = Attachment.from_bytes(bytes, mime)
	if not result.ok:
		return _failure(result.code)
	result["image"] = result.texture.get_image()
	return result

func import_image(slot: String, source_path: String) -> Dictionary:
	if not SLOTS.has(slot):
		return _failure("INVALID_SLOT")
	var result := _read_image(source_path)
	if not result.ok:
		return result
	if slot == "local_agent_avatar":
		return save_cropped_image(slot, AvatarImage.fit_square(result.image))
	return _save_bytes(slot, result.bytes, MIME_EXTENSIONS[result.mime], result.texture)

func save_cropped_image(slot: String, image: Image) -> Dictionary:
	if not SLOTS.has(slot):
		return _failure("INVALID_SLOT")
	if image == null or image.is_empty():
		return _failure("INVALID_IMAGE")
	if not Attachment._dimensions_ok(image):
		return _failure("IMAGE_DIMENSIONS")
	var bytes := image.save_png_to_buffer()
	var result := _decode(bytes)
	if not result.ok:
		return result
	return _save_bytes(slot, bytes, "png", result.texture)

func _save_bytes(slot: String, bytes: PackedByteArray, extension: String, texture: Texture2D) -> Dictionary:
	if data_root.is_empty():
		return _failure("ASSET_STORE_UNCONFIGURED")
	var path := data_root.path_join("personalization").path_join(slot + "." + extension)
	var error := AtomicFile.write_bytes(path, bytes)
	if error != OK:
		return _failure("IMAGE_WRITE_FAILED")
	_remove_slot_files(slot, extension)
	return {"ok": true, "path": path, "texture": texture, "code": "OK"}

func load_texture(path: String) -> Texture2D:
	if path.is_empty():
		return null
	var result := _read_image(path)
	return result.get("texture") if result.ok else null

func clear_slot(slot: String) -> Error:
	if not SLOTS.has(slot):
		return ERR_INVALID_PARAMETER
	if data_root.is_empty():
		return ERR_UNCONFIGURED
	return _remove_slot_files(slot)

func _remove_slot_files(slot: String, keep_extension: String = "") -> Error:
	for extension in EXTENSIONS:
		if extension == keep_extension:
			continue
		var path := data_root.path_join("personalization").path_join(slot + "." + extension)
		if not FileAccess.file_exists(path):
			continue
		var error := DirAccess.remove_absolute(path)
		if error != OK:
			return error
	return OK

func _failure(code: String) -> Dictionary:
	return {"ok": false, "path": "", "texture": null, "image": null, "code": code}
