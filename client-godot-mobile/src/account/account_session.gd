extends RefCounted
## In-memory login session. Nothing here is serialized or written to disk.

var server_url := ""
var requested_username := ""
var user_id := ""
var login_token := ""
var message_token := ""
var character_id := ""
var generation := 0
var identity_resolved := false


func apply_login(server_address: String, username: String, data: Dictionary) -> bool:
	var login_token_value := str(data.get("login_token", ""))
	var message_token_value := str(data.get("message_token", ""))
	var user_id_value := str(data.get("user_id", ""))
	if login_token_value.is_empty() or message_token_value.is_empty() or user_id_value.is_empty():
		return false
	server_url = server_address
	requested_username = username
	user_id = user_id_value
	login_token = login_token_value
	message_token = message_token_value
	character_id = ""
	identity_resolved = false
	generation += 1
	return true


## The login response names the account, while history and live notices carry
## the stable account UUID. Adopt that UUID before binding the timeline.
func adopt_history_identity(value: String) -> bool:
	if not is_authenticated() or value.is_empty():
		return false
	if identity_resolved and value != user_id:
		return false
	user_id = value
	identity_resolved = true
	return true


func set_character(value: String) -> void:
	if is_authenticated() and not value.is_empty():
		character_id = value


func is_authenticated() -> bool:
	return not message_token.is_empty() and not login_token.is_empty() and not user_id.is_empty()


func identity_key() -> String:
	return "%s|%s|%s" % [server_url, user_id, character_id]


func clear() -> void:
	server_url = ""
	requested_username = ""
	user_id = ""
	login_token = ""
	message_token = ""
	character_id = ""
	identity_resolved = false
	generation += 1


## Safe diagnostics: tokens are never present in this dictionary.
func describe() -> Dictionary:
	return {
		"server_url": server_url,
		"user_id": user_id,
		"character_id": character_id,
		"generation": generation,
	}
