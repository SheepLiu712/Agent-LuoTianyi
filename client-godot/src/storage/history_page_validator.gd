extends RefCounted
## v2 正式序号与覆盖证明的纯校验器；不要求序号稠密，不从条数推算边界。

const JsonNumber = preload("res://src/domain/json_number.gd")
const MONTH_DAYS: Array[int] = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]


static func is_valid_page(page: Dictionary, epoch: String, through: int, limit: int, after: int = 0) -> bool:
	if epoch.is_empty() or str(page.get("history_epoch", "")) != epoch:
		return false
	if not page.get("items") is Array or not page.get("covered_range") is Dictionary:
		return false
	var bounds: Dictionary = page.get("covered_range", {})
	if not is_valid_index(bounds.get("after_index")) or not is_valid_index(bounds.get("through_index")):
		return false
	var lo := int(bounds.get("after_index", -1))
	if after < 0 or lo < after or lo > through or int(bounds.get("through_index", -1)) != through:
		return false
	if not _is_valid_continuation(page, lo, through, limit, after):
		return false
	return _are_valid_items(page.get("items", []), lo, through)


static func is_valid_media(media: Variant) -> bool:
	if not media is Array:
		return false
	var purposes := {}
	for medium in media:
		if not medium is Dictionary:
			return false
		var purpose: Variant = medium.get("purpose")
		if not purpose in ["image", "user_audio", "assistant_tts"]:
			return false
		if not medium.get("available") is bool or purposes.has(purpose):
			return false
		purposes[purpose] = true
	return true


static func is_valid_index(value: Variant) -> bool:
	return JsonNumber.parse_index(value) >= 0


static func _is_valid_continuation(page: Dictionary, lo: int, through: int, limit: int, after: int) -> bool:
	var items: Array = page.get("items", [])
	if not page.get("has_more") is bool or items.size() > limit:
		return false
	if not is_valid_index(page.get("snapshot_latest_index")):
		return false
	if int(page.get("snapshot_latest_index", -1)) < through:
		return false
	if bool(page.get("has_more", false)):
		return lo > after and lo < through and page.get("next_boundary") == lo and items.size() == limit
	return lo == after and page.get("next_boundary") == null


static func _are_valid_items(rows: Array, lo: int, hi: int) -> bool:
	var previous := lo
	var identities := {}
	for row in rows:
		if not row is Dictionary or not is_valid_index(row.get("index")):
			return false
		if not is_valid_timestamp(row.get("timestamp")):
			return false
		var index := int(row.get("index", -1))
		if index <= previous or index > hi:
			return false
		var uuid := str(row.get("uuid", ""))
		if uuid.is_empty() or identities.has(uuid):
			return false
		if not is_valid_media(row.get("media", [])):
			return false
		previous = index
		identities[uuid] = true
	return true


## 历史时间可以是非负 Unix 秒或服务端无时区日历串；缺失/非法类型拒绝整页。
static func is_valid_timestamp(value: Variant) -> bool:
	if value is int:
		return JsonNumber.parse_index(value) >= 0
	if value is float:
		return is_finite(value) and value >= 0 and JsonNumber.parse_index(floor(value)) >= 0
	if not value is String:
		return false
	var pattern := RegEx.new()
	pattern.compile(
		"^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])[ T]"
		+ "([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](\\.[0-9]{1,6})?$"
	)
	if pattern.search(value) == null:
		return false
	var year: int = value.substr(0, 4).to_int()
	var month: int = value.substr(5, 2).to_int()
	var day: int = value.substr(8, 2).to_int()
	var days_in_month := MONTH_DAYS[month - 1]
	var is_leap_year := year % 400 == 0 or (year % 4 == 0 and year % 100 != 0)
	if month == 2 and is_leap_year:
		days_in_month += 1
	if year < 1970 or day > days_in_month:
		return false
	var normalized: String = value.get_slice(".", 0).replace(" ", "T")
	var seconds := Time.get_unix_time_from_datetime_string(normalized)
	return JsonNumber.parse_index(seconds) >= 0 and Time.get_datetime_string_from_unix_time(seconds) == normalized
