extends RefCounted
## 与 Python network/agreement.py 相同的封闭 schema。JSON 数值由 Godot 解码为 float。
const FORMAT := "agreement.richtext.v1"

static func validate(value: Variant) -> Dictionary:
	if not _object(value, ["version", "title", "format", "blocks"]):
		return {}
	if not value.get("version") is String or value.version.is_empty():
		return {}
	if not _text(value.get("title")):
		return {}
	if value.get("format") != FORMAT or not value.get("blocks") is Array:
		return {}
	var blocks: Array = []
	for block in value.blocks:
		var normalized := _block(block)
		if normalized.is_empty():
			return {}
		blocks.append(normalized)
	if not _has_body(blocks):
		return {}
	return {"version":value.version, "title":value.title, "format":FORMAT, "blocks":blocks}

static func _block(value: Variant) -> Dictionary:
	if not _object(value, ["font_size", "align", "runs"]):
		return {}
	var size: Variant = value.get("font_size", 16)
	if not _font_size(size) or value.get("align", "justify") not in ["center", "justify"]:
		return {}
	if not value.get("runs") is Array or value.runs.is_empty():
		return {}
	var runs: Array = []
	for run in value.runs:
		var normalized := _run(run)
		if normalized.is_empty():
			return {}
		runs.append(normalized)
	return {"font_size":int(size), "align":value.get("align", "justify"), "runs":runs}

static func _run(value: Variant) -> Dictionary:
	if not _object(value, ["text", "bold"]):
		return {}
	if not value.get("text") is String or not value.get("bold", false) is bool:
		return {}
	return {"text":value.text, "bold":value.get("bold", false)}

static func _font_size(value: Variant) -> bool:
	if not (value is int or value is float):
		return false
	return is_finite(value) and value == floor(value) and value >= 12 and value <= 32

static func _object(value: Variant, allowed: Array) -> bool:
	if not value is Dictionary:
		return false
	for key in value:
		if key not in allowed:
			return false
	return true

static func _text(value: Variant) -> bool:
	return value is String and not value.strip_edges().is_empty()

static func _has_body(blocks: Array) -> bool:
	for block in blocks:
		for run in block.runs:
			if not run.text.strip_edges().is_empty():
				return true
	return false
