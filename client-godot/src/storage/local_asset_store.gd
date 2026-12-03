extends Resource
## 本地个性化图片存储：聊天壁纸、头像背景与本地角色头像。
## 只向界面返回已校验的图片或纹理，所有写入都走原子文件。

const Attachment = preload("res://src/media/image_attachment.gd")
const AvatarImageFraming = preload("res://src/media/avatar_image_framing.gd")
const AtomicFileWriter = preload("res://src/storage/atomic_file_writer.gd")

const SLOT_AVATAR_BG := "avatar_bg"
const SLOT_LOCAL_AGENT_AVATAR := "local_agent_avatar"
const SLOTS: Array[String] = ["chat_wallpaper", SLOT_AVATAR_BG, SLOT_LOCAL_AGENT_AVATAR]
const EXTENSIONS: Array[String] = ["png", "jpg", "jpeg", "webp"]
const MIME_EXTENSIONS: Dictionary = {
	"image/png": "png",
	"image/jpeg": "jpg",
	"image/webp": "webp",
}
const PERSONALIZATION_DIR := "personalization"
const CODE_OK := "OK"
const CODE_INVALID_SLOT := "INVALID_SLOT"
const CODE_INVALID_IMAGE := "INVALID_IMAGE"
const CODE_IMAGE_READ_FAILED := "IMAGE_READ_FAILED"
const CODE_IMAGE_TOO_LARGE := "IMAGE_TOO_LARGE"
const CODE_IMAGE_FORMAT := "IMAGE_FORMAT"
const CODE_IMAGE_DIMENSIONS := "IMAGE_DIMENSIONS"
const CODE_ASSET_STORE_UNCONFIGURED := "ASSET_STORE_UNCONFIGURED"
const CODE_IMAGE_WRITE_FAILED := "IMAGE_WRITE_FAILED"

@export var data_root := "user://"


func _init(root: String = "user://") -> void:
	data_root = root


func open_image(path: String) -> Dictionary:
	var result := _read_image(path)
	return {
		"ok": bool(result.get("ok", false)),
		"image": result.get("image"),
		"code": str(result.get("code", "")),
	}


func import_image(slot: String, source_path: String) -> Dictionary:
	if not SLOTS.has(slot):
		return _failure(CODE_INVALID_SLOT)
	var result := _read_image(source_path)
	if not bool(result.get("ok", false)):
		return result
	if slot == SLOT_LOCAL_AGENT_AVATAR:
		var image: Image = result.get("image")
		return save_cropped_image(slot, AvatarImageFraming.fit_square(image))
	var mime := str(result.get("mime", ""))
	return _save_bytes(
		slot,
		result.get("bytes", PackedByteArray()),
		str(MIME_EXTENSIONS.get(mime, "png")),
		result.get("texture"),
	)


func save_cropped_image(slot: String, image: Image) -> Dictionary:
	if not SLOTS.has(slot):
		return _failure(CODE_INVALID_SLOT)
	if not Attachment.is_within_dimension_limits(image):
		return _failure(CODE_IMAGE_DIMENSIONS)
	var bytes := image.save_png_to_buffer()
	var texture := ImageTexture.create_from_image(image)
	return _save_bytes(slot, bytes, "png", texture)


func load_texture(path: String) -> Texture2D:
	if path.is_empty():
		return null
	var result := _read_image(path)
	if not bool(result.get("ok", false)):
		return null
	return result.get("texture")


## 清除指定个性化槽的落盘图片；界面应在偏好保存成功后提交这一步。
func clear_slot(slot: String) -> Error:
	if slot not in SLOTS:
		return ERR_INVALID_PARAMETER
	if data_root.is_empty():
		return ERR_UNCONFIGURED
	return _remove_slot_files(slot)


func _read_image(path: String) -> Dictionary:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return _failure(CODE_IMAGE_READ_FAILED)
	var length := file.get_length()
	if length > Attachment.MAX_BYTES:
		file.close()
		return _failure(CODE_IMAGE_TOO_LARGE)
	var bytes := file.get_buffer(length)
	file.close()
	if bytes.size() != length:
		return _failure(CODE_IMAGE_READ_FAILED)
	return _decode(bytes)


func _decode(bytes: PackedByteArray) -> Dictionary:
	var mime := Attachment.detect_mime(bytes)
	if not MIME_EXTENSIONS.has(mime):
		return _failure(CODE_IMAGE_FORMAT)
	if bytes.size() > Attachment.MAX_BYTES:
		return _failure(CODE_IMAGE_TOO_LARGE)
	var attachment: Dictionary = Attachment.decode_bytes(bytes, mime)
	if not bool(attachment.get("ok", false)):
		return _failure(str(attachment.get("code", CODE_INVALID_IMAGE)))
	var texture: Texture2D = attachment.get("texture")
	if texture == null:
		return _failure(CODE_INVALID_IMAGE)
	var image: Image = texture.get_image()
	if image == null:
		return _failure(CODE_INVALID_IMAGE)
	return {
		"ok": true,
		"path": "",
		"texture": texture,
		"image": image,
		"bytes": bytes,
		"mime": mime,
		"code": CODE_OK,
	}


func _save_bytes(
	slot: String,
	bytes: PackedByteArray,
	extension: String,
	texture: Texture2D
) -> Dictionary:
	if data_root.is_empty():
		return _failure(CODE_ASSET_STORE_UNCONFIGURED)
	var path := data_root.path_join(PERSONALIZATION_DIR).path_join(
		slot + "." + extension
	)
	var error := AtomicFileWriter.write_bytes(path, bytes)
	if error != OK:
		return _failure(CODE_IMAGE_WRITE_FAILED)
	_remove_slot_files(slot, extension)
	return {"ok": true, "path": path, "texture": texture, "code": CODE_OK}


func _remove_slot_files(slot: String, keep_extension: String = "") -> Error:
	for extension in EXTENSIONS:
		if extension == keep_extension:
			continue
		var path := data_root.path_join(PERSONALIZATION_DIR).path_join(
			slot + "." + extension
		)
		if not FileAccess.file_exists(path):
			continue
		var error := DirAccess.remove_absolute(path)
		if error != OK:
			return error
	return OK


func _failure(code: String) -> Dictionary:
	return {
		"ok": false,
		"path": "",
		"texture": null,
		"image": null,
		"code": code,
	}
