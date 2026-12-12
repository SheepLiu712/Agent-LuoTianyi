extends RefCounted
## 统一操作结果格式：{ok: bool, code: String, detail: String, data: Dictionary}。


static func ok(data: Dictionary = {}) -> Dictionary:
	return {"ok": true, "code": "OK", "detail": "", "data": data}


static func fail(code: String, detail: String = "", data: Dictionary = {}) -> Dictionary:
	return {"ok": false, "code": code, "detail": detail, "data": data}
