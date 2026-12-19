extends RefCounted
## 平台无关的磁盘查询契约：未知量一律返回 -1 字节。

const KEY_DIRECTORY_BYTES := "directory_bytes"
const KEY_TOTAL_BYTES := "total_bytes"
const KEY_FREE_BYTES := "free_bytes"
const KEY_FILE_COUNT := "file_count"
const UNKNOWN_SIZE := -1
const CODE_STORAGE_UNAVAILABLE := "STORAGE_UNAVAILABLE"


func query_directory(_path: String) -> Dictionary:
	return {
		KEY_DIRECTORY_BYTES: UNKNOWN_SIZE,
		KEY_TOTAL_BYTES: UNKNOWN_SIZE,
		KEY_FREE_BYTES: UNKNOWN_SIZE,
		KEY_FILE_COUNT: UNKNOWN_SIZE,
		"code": CODE_STORAGE_UNAVAILABLE,
	}


func read_login_profile() -> Dictionary:
	return {"ok": false, "code": CODE_STORAGE_UNAVAILABLE, "data": {}}


func write_login_profile(_data: Dictionary) -> Error:
	return ERR_UNAVAILABLE


func read_login_token(_server: String, _username: String) -> Dictionary:
	return {"ok": false, "code": CODE_STORAGE_UNAVAILABLE, "token": ""}


func save_login_token(_server: String, _username: String, _token: String) -> Error:
	return ERR_UNAVAILABLE


func forget_login_token(_server: String, _username: String) -> Error:
	return ERR_UNAVAILABLE


func read_registration(_server: String, _username: String) -> Dictionary:
	return {"ok": false, "code": CODE_STORAGE_UNAVAILABLE, "data": {}}


func save_registration(_server: String, _username: String, _record: Dictionary) -> Error:
	return ERR_UNAVAILABLE


func clear_registration(_server: String, _username: String) -> Error:
	return ERR_UNAVAILABLE
