extends RefCounted
## Color inputs are normalized to sRGB; invalid inputs never silently become black.


static func try_parse_color(raw: Variant) -> Dictionary:
	if raw is Color:
		return _success(raw)
	if raw is String:
		var text: String = raw.strip_edges()
		if Color.html_is_valid(text):
			return _success(Color.html(text))
	if raw is Array:
		return _parse_channels(raw, 1.0)
	if raw is Dictionary:
		return _parse_dictionary(raw)
	return _failure()


static func parse_color(raw: Variant, fallback: Color = Color.TRANSPARENT) -> Color:
	var result := try_parse_color(raw)
	return result["color"] if result["ok"] else fallback


static func to_hex(color: Color) -> String:
	return "#" + color.to_html(not is_equal_approx(color.a, 1.0)).to_upper()


static func _parse_dictionary(raw: Dictionary) -> Dictionary:
	var result: Dictionary
	if raw.has_all(["r8", "g8", "b8"]):
		result = _parse_channels([raw["r8"], raw["g8"], raw["b8"], raw.get("a8", 255)], 255.0)
	elif raw.has_all(["r", "g", "b"]):
		result = _parse_channels([raw["r"], raw["g"], raw["b"], raw.get("a", 1.0)], 1.0)
	else:
		return _failure()
	if result["ok"] and raw.get("space", "srgb") == "linear":
		var color: Color = result["color"]
		return _success(color.linear_to_srgb())
	return result


static func _parse_channels(channels: Array, maximum: float) -> Dictionary:
	if channels.size() != 3 and channels.size() != 4:
		return _failure()
	for channel: Variant in channels:
		if not _valid_channel(channel, maximum):
			return _failure()
	var alpha: float = float(channels[3]) if channels.size() == 4 else maximum
	if maximum == 255.0:
		return _success(Color.from_rgba8(int(channels[0]), int(channels[1]), int(channels[2]), int(alpha)))
	return _success(Color(float(channels[0]), float(channels[1]), float(channels[2]), alpha))


static func _valid_channel(channel: Variant, maximum: float) -> bool:
	if not (channel is int or channel is float):
		return false
	var number := float(channel)
	if not is_finite(number) or number < 0.0 or number > maximum:
		return false
	return maximum != 255.0 or number == floorf(number)


static func _success(color: Color) -> Dictionary:
	return {"ok": true, "color": color}


static func _failure() -> Dictionary:
	return {"ok": false, "color": Color.TRANSPARENT}
