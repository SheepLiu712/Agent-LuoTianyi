extends RefCounted
## 渲染 AgreementDocument.validate 返回的文档；原生富文本栈保证 HTML / BBCode 始终是正文。

const AgreementDocument = preload("res://src/domain/agreement_document.gd")
const EMPTY_LINE_MARKER := "\u200b"


class AgreementLine:
	extends RefCounted
	var runs: Array[Dictionary] = []


static func render(view: RichTextLabel, document: Dictionary) -> void:
	view.autowrap_mode = TextServer.AUTOWRAP_ARBITRARY
	view.clear()
	var is_first := true
	var blocks: Array[Dictionary] = []
	blocks.assign(document.get("blocks", []))
	for block in blocks:
		var runs: Array[Dictionary] = []
		runs.assign(block.get("runs", []))
		for line in _split_lines(runs):
			if not is_first:
				view.newline()
			_render_line(view, block, line.runs)
			is_first = false


static func _split_lines(runs: Array[Dictionary]) -> Array[AgreementLine]:
	var lines: Array[AgreementLine] = [AgreementLine.new()]
	for run in runs:
		var normalized := str(run.get("text", "")).replace("\r\n", "\n").replace("\r", "\n")
		var parts := normalized.split("\n", true)
		for index in parts.size():
			if index > 0:
				lines.append(AgreementLine.new())
			if not parts[index].is_empty():
				lines[-1].runs.append({"text": parts[index], "bold": bool(run.get("bold", false))})
	return lines


static func _render_line(view: RichTextLabel, block: Dictionary, runs: Array[Dictionary]) -> void:
	var is_centered: bool = block.get("align", AgreementDocument.ALIGN_JUSTIFY) == AgreementDocument.ALIGN_CENTER
	var alignment := HORIZONTAL_ALIGNMENT_CENTER if is_centered else HORIZONTAL_ALIGNMENT_LEFT
	view.push_paragraph(alignment, Control.TEXT_DIRECTION_AUTO)
	view.push_font_size(int(block.get("font_size", AgreementDocument.DEFAULT_FONT_SIZE)))
	for run in runs:
		var is_bold := bool(run.get("bold", false))
		if is_bold:
			view.push_bold()
		view.add_text(str(run.get("text", "")))
		if is_bold:
			view.pop()
	# 空显示行保留正常行高，不引入可执行的富文本标记。
	if runs.is_empty():
		view.add_text(EMPTY_LINE_MARKER)
	view.pop()
	view.pop()
