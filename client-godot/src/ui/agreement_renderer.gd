extends RefCounted
## 使用原生富文本栈和 add_text，正文中的 HTML / BBCode 均当作文字。

static func render(view: RichTextLabel, document: Dictionary) -> void:
	view.clear()
	var first := true
	for block in document.blocks:
		for line in split_lines(block.runs):
			if not first: view.newline()
			_render_line(view, block, line)
			first = false

static func split_lines(runs: Array) -> Array:
	var lines: Array = [[]]
	for run in runs:
		var parts: PackedStringArray = run.text.split("\n", true)
		for index in parts.size():
			if index > 0: lines.append([])
			if not parts[index].is_empty():
				lines[-1].append({"text":parts[index], "bold":run.bold})
	return lines

static func _render_line(view: RichTextLabel, block: Dictionary, runs: Array) -> void:
	var alignment := HORIZONTAL_ALIGNMENT_CENTER if block.align == "center" else HORIZONTAL_ALIGNMENT_FILL
	view.push_paragraph(alignment, Control.TEXT_DIRECTION_AUTO, "", TextServer.STRUCTURED_TEXT_DEFAULT,
		TextServer.JUSTIFICATION_WORD_BOUND | TextServer.JUSTIFICATION_KASHIDA | TextServer.JUSTIFICATION_SKIP_LAST_LINE)
	view.push_font_size(block.font_size)
	for run in runs:
		if run.bold: view.push_bold()
		view.add_text(run.text)
		if run.bold: view.pop()
	# 空显示行仍占一个正常文字行高，但不引入可执行标记。
	if runs.is_empty(): view.add_text("\u200b")
	view.pop()
	view.pop()
