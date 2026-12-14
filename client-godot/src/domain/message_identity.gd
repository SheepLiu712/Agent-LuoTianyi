extends RefCounted
class_name MessageIdentity
## 本地消息收到回执后仍以本地 id 为主键，直到正式历史行替换它。

const LOCAL := "local"
const SERVER := "server"

var id: String
var id_source: String
var client_request_id: String
var server_uuid: String


func _init(primary_id: String = "", source: String = LOCAL) -> void:
	id = primary_id
	id_source = source
	client_request_id = id if is_local() else ""
	server_uuid = "" if is_local() else id


static func from_dict(data: Dictionary, default_source: String = LOCAL) -> MessageIdentity:
	var source := str(data.get("id_source", default_source))
	var identity := MessageIdentity.new(str(data.get("id", "")), LOCAL if source == LOCAL else SERVER)
	var request: Variant = data.get("client_request_id")
	if request is String and not request.is_empty():
		identity.client_request_id = request
	if identity.is_local():
		identity.server_uuid = str(data.get("server_uuid", ""))
	return identity


func is_local() -> bool:
	return id_source == LOCAL


func apply_receipt(receipt: Dictionary) -> void:
	server_uuid = str(receipt.get("message_uuid", server_uuid))
	client_request_id = str(receipt.get("client_request_id", id))


func matches(uuid: String, request_id: String) -> bool:
	return (
		(not uuid.is_empty() and server_uuid == uuid)
		or (not request_id.is_empty() and client_request_id == request_id)
	)


func to_dict() -> Dictionary:
	return {
		"id": id, "id_source": id_source, "client_request_id": client_request_id, "server_uuid": server_uuid,
	}
