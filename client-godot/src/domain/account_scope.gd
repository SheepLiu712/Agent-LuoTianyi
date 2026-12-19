extends RefCounted

const Character = preload("res://src/domain/character.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")


static func compute_key(server: String, username: String) -> String:
	var address := ServerAddress.normalize(server)
	if address.is_empty() or username.is_empty():
		return ""
	return JSON.stringify([address, username]).sha256_text()


## 登录前只能按用户名查找凭据。登录后的会话数据必须使用服务端确认的账号与角色。
static func cache_key(session: Dictionary) -> String:
	var address := ServerAddress.normalize(str(session.get("server", "")))
	var user_id := str(session.get("user_id", ""))
	var character := str(session.get("character_id", Character.DEFAULT_ID))
	if address.is_empty() or user_id.is_empty() or character.is_empty():
		return ""
	return JSON.stringify([address, user_id, character]).sha256_text()
