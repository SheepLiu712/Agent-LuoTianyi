extends RefCounted
## 与 Python network/agreement.py 相同的封闭 schema。JSON 数值由 Godot 解码为 float。

const JsonNumber = preload("res://src/domain/json_number.gd")
const FORMAT := "agreement.richtext.v1"
const DEFAULT_FONT_SIZE := 16
const MIN_FONT_SIZE := 12
const MAX_FONT_SIZE := 32
const ALIGN_CENTER := "center"
const ALIGN_JUSTIFY := "justify"

static func validate(value: Variant) -> Dictionary:
	if not _object(value, ["version", "title", "format", "blocks"]):
		return {}
	var version: Variant = value.get("version")
	if not version is String or version.is_empty():
		return {}
	var title: Variant = value.get("title")
	if not _text(title):
		return {}
	var blocks_value: Variant = value.get("blocks")
	if value.get("format") != FORMAT or not blocks_value is Array:
		return {}
	var blocks: Array[Dictionary] = []
	for block in blocks_value:
		var normalized := _block(block)
		if normalized.is_empty():
			return {}
		blocks.append(normalized)
	if not _has_body(blocks):
		return {}
	return {"version": version, "title": title, "format": FORMAT, "blocks": blocks}

static func _block(value: Variant) -> Dictionary:
	if not _object(value, ["font_size", "align", "runs"]):
		return {}
	var size: Variant = value.get("font_size", DEFAULT_FONT_SIZE)
	var alignment: Variant = value.get("align", ALIGN_JUSTIFY)
	if not _font_size(size) or alignment not in [ALIGN_CENTER, ALIGN_JUSTIFY]:
		return {}
	var runs_value: Variant = value.get("runs")
	if not runs_value is Array or runs_value.is_empty():
		return {}
	var runs: Array[Dictionary] = []
	for run in runs_value:
		var normalized := _run(run)
		if normalized.is_empty():
			return {}
		runs.append(normalized)
	return {"font_size": int(size), "align": alignment, "runs": runs}

static func _run(value: Variant) -> Dictionary:
	if not _object(value, ["text", "bold"]):
		return {}
	var text: Variant = value.get("text")
	var is_bold: Variant = value.get("bold", false)
	if not text is String or not is_bold is bool:
		return {}
	return {"text": text, "bold": is_bold}

static func _font_size(value: Variant) -> bool:
	var size := JsonNumber.parse_index(value)
	return size >= MIN_FONT_SIZE and size <= MAX_FONT_SIZE

static func _object(value: Variant, allowed: Array[String]) -> bool:
	if not value is Dictionary:
		return false
	for key in value:
		if key not in allowed:
			return false
	return true

static func _text(value: Variant) -> bool:
	return value is String and not value.strip_edges().is_empty()

static func _has_body(blocks: Array[Dictionary]) -> bool:
	for block in blocks:
		var runs: Array[Dictionary] = []
		runs.assign(block.get("runs", []))
		for run in runs:
			if not str(run.get("text", "")).strip_edges().is_empty():
				return true
	return false
