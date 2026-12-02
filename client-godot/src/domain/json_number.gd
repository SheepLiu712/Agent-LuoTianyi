extends RefCounted
## JSON 数字的统一判断口径。Godot 的 JSON 解析把所有数字都解析成 float，
## 所以服务端发来的序号、条数不能用 `is int` 判断。

## float 能精确表示的最大整数（2^53 - 1）；更大的值已经丢失精度，不能当作序号。
const MAX_SAFE_INTEGER := 9007199254740991


## int 或有限、无小数部分的非负 float 返回对应的 int；其余输入（含 bool、字符串、负数）返回 -1。
static func parse_index(value: Variant) -> int:
	if value is int:
		return value if value >= 0 else -1
	if not value is float:
		return -1
	var number: float = value
	if not is_finite(number) or number < 0.0 or number != floor(number) or number > MAX_SAFE_INTEGER:
		return -1
	return int(number)
