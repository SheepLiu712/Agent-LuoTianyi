extends RefCounted
## v2 正式序号与覆盖证明；不要求序号稠密，不从条数推算边界。


static func valid_page(page: Dictionary, epoch: String, through: int, limit: int) -> bool:
	if epoch.is_empty() or str(page.get("history_epoch", "")) != epoch:
		return false
	if not page.get("items") is Array or not page.get("covered_range") is Dictionary:
		return false
	var bounds: Dictionary = page.covered_range
	if not valid_index(bounds.get("after_index")) or not valid_index(bounds.get("through_index")):
		return false
	var lo := int(bounds.after_index)
	if lo > through or int(bounds.through_index) != through:
		return false
	if not _valid_continuation(page, lo, through, limit):
		return false
	return _valid_items(page.items, lo, through)


static func _valid_continuation(page: Dictionary, lo: int, through: int, limit: int) -> bool:
	if not page.get("has_more") is bool or page.items.size() > limit:
		return false
	if not valid_index(page.get("snapshot_latest_index")) or int(page.snapshot_latest_index) < through:
		return false
	if page.has_more:
		return lo > 0 and lo < through and page.get("next_boundary") == lo and page.items.size() == limit
	return lo == 0 and page.get("next_boundary") == null


static func _valid_items(rows: Array, lo: int, hi: int) -> bool:
	var previous := lo
	var identities := {}
	for row in rows:
		if not row is Dictionary or not valid_index(row.get("index")):
			return false
		if int(row.index) <= previous or int(row.index) > hi:
			return false
		if not row.get("uuid") is String or str(row.uuid).is_empty() or identities.has(row.uuid):
			return false
		if not valid_media(row.get("media", [])):
			return false
		previous = int(row.index)
		identities[row.uuid] = true
	return true


static func valid_media(media: Variant) -> bool:
	if not media is Array:
		return false
	var purposes := {}
	for medium in media:
		if not medium is Dictionary or not medium.get("purpose") in ["image", "user_audio", "assistant_tts"]:
			return false
		if not medium.get("available") is bool or purposes.has(medium.purpose):
			return false
		purposes[medium.purpose] = true
	return true


static func valid_index(value: Variant) -> bool:
	return (value is float or value is int) and is_finite(float(value)) and value >= 0 and value == floor(float(value))
