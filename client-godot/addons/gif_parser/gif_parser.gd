extends RefCounted
## Small, dependency-free GIF89a decoder.
## Produces fully composed RGBA frames plus per-frame delays. It intentionally
## stops at the static image contract limits used by the image cache.

const MAX_SIDE := 8192
const MAX_PIXELS := 16000000
const MAX_FRAMES := 1000


static func decode(bytes: PackedByteArray, max_frames: int = MAX_FRAMES) -> Dictionary:
	if bytes.size() < 13:
		return _failure("INVALID_IMAGE")
	var signature := bytes.slice(0, 6).get_string_from_ascii()
	if signature != "GIF87a" and signature != "GIF89a":
		return _failure("IMAGE_FORMAT")
	var width := bytes.decode_u16(6)
	var height := bytes.decode_u16(8)
	if width < 1 or height < 1 or width > MAX_SIDE or height > MAX_SIDE or width * height > MAX_PIXELS:
		return _failure("IMAGE_DIMENSIONS")
	var packed := int(bytes[10])
	var table_size := 0
	var global_table := PackedByteArray()
	var pos := 13
	if packed & 0x80:
		table_size = 2 << (packed & 0x07)
		if pos + table_size * 3 > bytes.size():
			return _failure("INVALID_IMAGE")
		global_table = bytes.slice(pos, pos + table_size * 3)
		pos += table_size * 3
	var canvas := Image.create(width, height, false, Image.FORMAT_RGBA8)
	canvas.fill(Color(0, 0, 0, 0))
	var frames: Array[Image] = []
	var durations: PackedFloat32Array = []
	var transparent := -1
	var delay := 0.1
	var disposal := 0
	var previous_disposal := 0
	var previous_rect := Rect2i()
	var previous_snapshot: Image = null
	while pos < bytes.size():
		var marker := int(bytes[pos])
		pos += 1
		if marker == 0x3b:
			break
		if marker == 0x21:
			if pos >= bytes.size():
				return _failure("INVALID_IMAGE")
			var label := int(bytes[pos])
			pos += 1
			if label == 0xf9:
				if pos >= bytes.size() or int(bytes[pos]) < 4 or pos + 5 > bytes.size():
					return _failure("INVALID_IMAGE")
				var control := int(bytes[pos + 1])
				disposal = (control >> 2) & 0x07
				delay = maxf(0.01, float(bytes.decode_u16(pos + 2)) * 0.01)
				transparent = int(bytes[pos + 4]) if control & 0x01 else -1
				pos += 1 + int(bytes[pos])
				pos = _skip_sub_blocks(bytes, pos)
			else:
				pos = _skip_sub_blocks(bytes, pos)
			continue
		if marker != 0x2c:
			return _failure("INVALID_IMAGE")
		if pos + 9 > bytes.size():
			return _failure("INVALID_IMAGE")
		var left := bytes.decode_u16(pos)
		var top := bytes.decode_u16(pos + 2)
		var frame_width := bytes.decode_u16(pos + 4)
		var frame_height := bytes.decode_u16(pos + 6)
		var image_flags := int(bytes[pos + 8])
		pos += 9
		if frame_width < 1 or frame_height < 1 or left + frame_width > width or top + frame_height > height:
			return _failure("IMAGE_DIMENSIONS")
		var table := global_table
		if image_flags & 0x80:
			var local_size := 2 << (image_flags & 0x07)
			if pos + local_size * 3 > bytes.size():
				return _failure("INVALID_IMAGE")
			table = bytes.slice(pos, pos + local_size * 3)
			pos += local_size * 3
		if table.is_empty() or pos >= bytes.size():
			return _failure("INVALID_IMAGE")
		var minimum := int(bytes[pos])
		pos += 1
		var compressed := PackedByteArray()
		var next := _read_sub_blocks(bytes, pos)
		if not next.ok:
			return _failure("INVALID_IMAGE")
		compressed = next.data
		pos = next.next
		if previous_disposal == 2:
			_clear_rect(canvas, previous_rect)
		elif previous_disposal == 3 and previous_snapshot != null:
			canvas = previous_snapshot.duplicate()
		var snapshot: Image = canvas.duplicate() if disposal == 3 else null
		var indices := _lzw(compressed, minimum, frame_width * frame_height)
		if indices.is_empty():
			return _failure("INVALID_IMAGE")
		_draw_frame(canvas, indices, table, transparent, Rect2i(left, top, frame_width, frame_height),
			frame_height, image_flags & 0x40)
		frames.append(canvas.duplicate())
		durations.append(delay)
		previous_disposal = disposal
		previous_rect = Rect2i(left, top, frame_width, frame_height)
		previous_snapshot = snapshot
		if frames.size() >= max_frames:
			break
	if frames.is_empty():
		return _failure("INVALID_IMAGE")
	return {"ok": true, "code": "OK", "width": width, "height": height,
		"frames": frames, "durations": durations}


static func _read_sub_blocks(bytes: PackedByteArray, start: int) -> Dictionary:
	var data := PackedByteArray()
	var pos := start
	while pos < bytes.size():
		var size := int(bytes[pos])
		pos += 1
		if size == 0:
			return {"ok": true, "data": data, "next": pos}
		if pos + size > bytes.size():
			return {"ok": false}
		data.append_array(bytes.slice(pos, pos + size))
		pos += size
	return {"ok": false}


static func _skip_sub_blocks(bytes: PackedByteArray, start: int) -> int:
	var result := _read_sub_blocks(bytes, start)
	return int(result.next) if result.get("ok", false) else bytes.size()


static func _lzw(data: PackedByteArray, minimum: int, expected: int) -> PackedByteArray:
	if minimum < 2 or minimum > 8:
		return PackedByteArray()
	var clear := 1 << minimum
	var end := clear + 1
	var dictionary: Array = []
	for value in clear:
		var single := PackedByteArray()
		single.append(value)
		dictionary.append(single)
	dictionary.append(PackedByteArray())
	dictionary.append(PackedByteArray())
	var code_size := minimum + 1
	var bit_pos := 0
	var previous := -1
	var output := PackedByteArray()
	while bit_pos + code_size <= data.size() * 8:
		var code := _read_code(data, bit_pos, code_size)
		bit_pos += code_size
		if code == clear:
			dictionary.resize(clear + 2)
			code_size = minimum + 1
			previous = -1
			continue
		if code == end:
			break
		var entry: PackedByteArray
		if code < dictionary.size():
			entry = dictionary[code]
		elif code == dictionary.size() and previous >= 0:
			var previous_entry: PackedByteArray = dictionary[previous]
			entry = previous_entry.duplicate()
			entry.append(previous_entry[0])
		else:
			return PackedByteArray()
		output.append_array(entry)
		if previous >= 0 and dictionary.size() < 4096:
			var added: PackedByteArray = dictionary[previous].duplicate()
			added.append(entry[0])
			dictionary.append(added)
			if dictionary.size() == (1 << code_size) and code_size < 12:
				code_size += 1
		previous = code
		if output.size() >= expected:
			break
	return output


static func _read_code(data: PackedByteArray, bit_pos: int, size: int) -> int:
	var value := 0
	for index in size:
		var offset := bit_pos + index
		var byte_index := offset >> 3
		if byte_index >= data.size():
			return -1
		value |= ((int(data[byte_index]) >> (offset & 7)) & 1) << index
	return value


static func _draw_frame(canvas: Image, indices: PackedByteArray, table: PackedByteArray,
		transparent: int, rect: Rect2i, height: int, interlaced: bool) -> void:
	var order: Array[int] = []
	if interlaced:
		for spec in [[0, 8], [4, 8], [2, 4], [1, 2]]:
			for row in range(int(spec[0]), height, int(spec[1])):
				order.append(row)
	else:
		for row in height:
			order.append(row)
	var cursor := 0
	for local_y in order:
		for local_x in rect.size.x:
			if cursor >= indices.size():
				return
			var index := int(indices[cursor])
			cursor += 1
			if index == transparent or index * 3 + 2 >= table.size():
				continue
			canvas.set_pixel(rect.position.x + local_x, rect.position.y + local_y,
				Color(float(table[index * 3]) / 255.0, float(table[index * 3 + 1]) / 255.0,
					float(table[index * 3 + 2]) / 255.0, 1.0))


static func _clear_rect(canvas: Image, rect: Rect2i) -> void:
	for y in range(rect.position.y, rect.end.y):
		for x in range(rect.position.x, rect.end.x):
			canvas.set_pixel(x, y, Color(0, 0, 0, 0))


static func _failure(code: String) -> Dictionary:
	return {"ok": false, "code": code}
